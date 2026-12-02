#!/usr/bin/env bash
# Live deploy of lp-guard v2: one guard per position, made by GuardFactory on Base (8453), each with its own clock
# (a GuardTimer clone) deployed by TimerHub on Reactive mainnet (1597) when the factory announces the guard.
# Needs .env.live with LIVE_PRIVATE_KEY / LIVE_ADDRESS (the deploy-only wallet: ETH on Base, REACT on Reactive).
# Usage: script/live-v2.sh deploy | status
# Order (the factory and the hub name each other):
#   0. Money: both balances are checked and the hub seed is capped before anything is sent.
#   1. Base: PoolMath, GuardMeter, GuardExt, GuardCompound, PositionGuard (the implementation every guard clones).
#   2. The hub's address on Reactive is predicted from the signer's Reactive nonce, and the timer
#      implementation's from the hub (nonce 1: it is the first contract the hub creates).
#   3. Base: GuardFactory with that hub and the clone code hash of that timer implementation.
#   4. Reactive: TimerHub for that factory, sent with exactly the predicted nonce.
#   5. Checks: hub at the predicted address, same timer code hash on both sides, same timer address for a sample guard.
#   6. The hub owes nothing and holds enough REACT for the first clock; the factory holds the expected addresses.
# Every deploy saves the address it will land at (signer + nonce) BEFORE broadcasting; a rerun adopts a contract that
# landed there instead of deploying again. The state file is bound to the signer, the chains, the committed source
# tree and every constant: change any of them and the script refuses to reuse it.
# Subscriptions: the hub's constructor subscribes to the factory's GuardCreated through the system contract and
# reverts if that fails, so a hub with code is a subscribed hub. The end-to-end proof is door 1: the guard's clock appears.
set -euo pipefail
cd "$(dirname "$0")/.."
ENV_FILE="${ENV_FILE:-.env.live}"
set -a; . "./$ENV_FILE"; set +a
export PATH="/c/Users/User/tools/foundry:$PATH"
BASE_RPC="${BASE_RPC:-https://mainnet.base.org}"
REACT_RPC="${REACT_RPC:-https://mainnet-rpc.rnk.dev/}"
STATE="${STATE:-.live-state-v2}"

PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068    # Reactive callback proxy on Base mainnet
NPM=0x4857DB576eE0e45F10525eC59527BfD10beeC60b      # Aero Slipstream position manager (factory 0x9CB2…7a76, same as the pools)
AERO=0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee     # the AERO the gauges pay (fork test: claimed and compounded)
SUGAR=0x0AD09A66af0154a84e86F761313d02d0abB6edd5     # Aero SugarHelper
WREACT=0xeDAcC73AE9f73235934f72a43388404E4a2C4A24    # REACT on Base
BASE_BRIDGE=0xe68eAD313A33A78E0B00e25aE22800D4455cd5C8
REACT_BRIDGE=0xCAe30c6Ca71E830bE6370d110758e76fB9e44D9B
KYBER=0x6131B5fae19EA4f9D964eAc0408E4408b66337b5     # KyberSwap MetaAggregationRouterV2 (Base)
SYSTEM=0x8888888888888888888888888888888888888888    # Reactive system contract: bills, tracks debt
REG_FEE=0.1ether          # REACT each clock pays the hub back for deploying it
MIN_START=2ether          # REACT a clock needs on hand to switch on
MIN_REACT=5ether          # least REACT the factory buys for a new guard (covers start + fee + the bridge's cut)
MIN_CHECK_RESERVE=0.0001ether  # least ETH a new guard gets for its Base callbacks
HUB_VALUE="${HUB_VALUE:-2ether}"  # REACT the hub starts with (pays for deploying clocks until they pay it back)
HUB_VALUE_MAX=3           # REACT: a larger seed is refused
HUB_LEAST=1               # REACT the hub must hold, with no debt, before door 1
BASE_NEED=0.00025         # ETH on Base before the first Base deploy (rehearsal used 0.000119 + L1 fees)
REACT_GAS=1               # REACT for the hub's deploy gas on top of the seed

touch "$STATE"; . "./$STATE"
save() { echo "$1=$2" >> "$STATE"; }
# a failed read stops the script; only the subcommand is named (never the arguments: no key can reach a log)
read_() { local v; v=$(cast "$@" 2>/dev/null) || { echo "read failed: cast $1" >&2; exit 1; }
  [ -n "$v" ] || { echo "read failed: cast $1 returned nothing" >&2; exit 1; }; echo "$v"; }
lc() { echo "$1" | tr 'A-F' 'a-f'; }
ge() { python -I -c "import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)" "$1" "$2"; }
has_code() { # explicit: an RPC failure stops the script instead of reading as "deployed"
  local c
  c=$(cast code "$1" --rpc-url "$2" 2>/dev/null) || { echo "read failed: code at $1" >&2; exit 1; }
  [ -n "$c" ] || { echo "read failed: empty code reply for $1" >&2; exit 1; }
  [ "$c" != "0x" ]
}

BASE_ID=$(read_ chain-id --rpc-url "$BASE_RPC"); REACT_ID=$(read_ chain-id --rpc-url "$REACT_RPC")
[ "$BASE_ID" = 8453 ] && [ "$REACT_ID" = 1597 ] || { echo "expected Base 8453 and Reactive 1597, got $BASE_ID / $REACT_ID"; exit 1; }

# the key that signs is the wallet every address is predicted from
SIGNER=$(cast wallet address --private-key "$LIVE_PRIVATE_KEY" 2>/dev/null) || { echo "cannot derive the signer from LIVE_PRIVATE_KEY"; exit 1; }
[ "$(lc "$SIGNER")" = "$(lc "$LIVE_ADDRESS")" ] || { echo "LIVE_PRIVATE_KEY signs for $SIGNER, not LIVE_ADDRESS $LIVE_ADDRESS"; exit 1; }

# the state file belongs to one signer, these chains, this committed source tree and these constants
[ -z "$(git status --porcelain src lib foundry.toml remappings.txt)" ] || { echo "src/, lib/ or the build settings have uncommitted changes: commit them first"; exit 1; }
CFG=$(read_ keccak "cfg|$(lc "$SIGNER")|$BASE_ID|$REACT_ID|$BASE_RPC|$REACT_RPC|$(git rev-parse HEAD:src)|$(git rev-parse HEAD:lib)|$(git hash-object foundry.toml remappings.txt | tr '\n' ,)|$(forge --version 2>/dev/null | head -1)|$PROXY|$NPM|$AERO|$SUGAR|$WREACT|$BASE_BRIDGE|$REACT_BRIDGE|$KYBER|$REG_FEE|$MIN_START|$MIN_REACT|$MIN_CHECK_RESERVE|$HUB_VALUE")
if [ -z "${CFG_SAVED:-}" ]; then save CFG_SAVED "$CFG"; CFG_SAVED=$CFG
elif [ "$CFG_SAVED" != "$CFG" ]; then echo "$STATE was made with another signer/chains/source/constants: refusing to reuse it"; exit 1; fi

# the signer's next nonce on a chain, refusing while any of its transactions is still pending there
quiet() { # quiet <rpc>
  local a b
  a=$(read_ nonce "$SIGNER" --rpc-url "$1"); b=$(read_ nonce "$SIGNER" --block pending --rpc-url "$1")
  [ "$a" = "$b" ] || { echo "signer has pending transactions on $1 ($a mined, $b pending): wait for them" >&2; exit 1; }
  echo "$a"
}

# PoolMath runs inside the guard (DELEGATECALL): link only our exact code
check_pm() {
  local want got
  want=$(lc "$(forge inspect src/lib/PoolMath.sol:PoolMath deployedBytecode)")
  if [ "${want:0:44}" = "0x730000000000000000000000000000000000000000" ]; then
    want="0x73$(lc "$1" | sed 's/^0x//')${want:44}"
  fi
  if [ "${want:0:16}" = "0x6080604052307f" ] && [ "${want:16:64}" = "$(printf '0%.0s' {1..64})" ]; then
    want="0x6080604052307f000000000000000000000000$(lc "$1" | sed 's/^0x//')${want:80}"
  fi
  got=$(lc "$(read_ code "$1" --rpc-url "$BASE_RPC")")
  [ "$got" = "$want" ] || { echo "code at PoolMath $1 is not our PoolMath: refusing to link"; exit 1; }
}

# our code at <addr>? verify <artifact> <addr> <rpc> [library]
verify() {
  local c
  c=$(cast code "$2" --rpc-url "$3" 2>/dev/null) || { echo "read failed: code at $2" >&2; exit 1; }
  printf %s "$c" | python -I script/verify_code.py "out/$1" - ${4:-} || { echo "code at $2 is not our $1: refusing to use it"; exit 1; }
}
# imm <addr> <rpc> <getter> <expected>: a constructor value, read back (the code check masks immutables)
imm() { [ "$(lc "$(read_ call "$1" "$3" --rpc-url "$2" | awk '{print $1}')")" = "$(lc "$4")" ] || { echo "$1 $3 is not $4"; exit 1; }; }

# create <label> <var> <rpc> <nonce it must use, or -> forge-create-args...
create() {
  local label=$1 var=$2 rpc=$3 want=$4; shift 4
  local pend="PEND_$var" n pred addr
  # a broadcast of an earlier run that landed: adopt it (only this signer at that nonce could put code there)
  if [ -n "${!pend:-}" ] && has_code "${!pend}" "$rpc"; then
    save "$var" "${!pend}"; eval "$var=${!pend}"; echo "$label: ${!pend} (landed in an earlier run, adopted)"; return
  fi
  n=$(quiet "$rpc")
  [ "$want" = "-" ] || [ "$n" = "$want" ] || { echo "$label must use nonce $want, the signer is at $n"; exit 1; }
  pred=$(read_ compute-address "$SIGNER" --nonce "$n" | awk '{print $NF}')
  save "$pend" "$pred"
  addr=$(forge create --broadcast --private-key "$LIVE_PRIVATE_KEY" --nonce "$n" --rpc-url "$rpc" "$@" | awk '/Deployed to/{print $3}') || true
  [ -n "$addr" ] || { echo "$label: no address came back. If it landed, it is at $pred: rerun and it is adopted."; exit 1; }
  [ "$(lc "$addr")" = "$(lc "$pred")" ] || { echo "$label landed at $addr, expected $pred"; exit 1; }
  save "$var" "$addr"; eval "$var=$addr"; echo "$label: $addr"
}

case "${1:-status}" in
deploy)
  forge build >/dev/null || { echo "build failed"; exit 1; }
  # ---- adopt deploys of an earlier run that landed but were not recorded ----
  for v in PM MT EX CP PG FA; do
    pv="PEND_$v"
    if [ -z "${!v:-}" ] && [ -n "${!pv:-}" ] && has_code "${!pv}" "$BASE_RPC"; then
      save "$v" "${!pv}"; eval "$v=${!pv}"; echo "$v: ${!pv} (landed in an earlier run, adopted)"
    fi
  done
  if [ -z "${HUB:-}" ] && [ -n "${HUB_NONCE:-}" ]; then
    HP=$(read_ compute-address "$SIGNER" --nonce "$HUB_NONCE" | awk '{print $NF}')
    if has_code "$HP" "$REACT_RPC"; then save HUB "$HP"; HUB=$HP; echo "TimerHub (Reactive): $HP (landed in an earlier run, adopted)"; fi
  fi

  # ---- 0. money, only for what is still to be sent ----
  ge "$HUB_VALUE_MAX" "${HUB_VALUE%ether}" || { echo "HUB_VALUE $HUB_VALUE is above the cap of $HUB_VALUE_MAX REACT"; exit 1; }
  ge "${HUB_VALUE%ether}" "$HUB_LEAST" || { echo "HUB_VALUE $HUB_VALUE is below the $HUB_LEAST REACT the hub must hold"; exit 1; }
  if [ -z "${PM:-}" ] || [ -z "${MT:-}" ] || [ -z "${EX:-}" ] || [ -z "${CP:-}" ] || [ -z "${PG:-}" ] || [ -z "${FA:-}" ]; then
    B=$(read_ balance "$SIGNER" --ether --rpc-url "$BASE_RPC")
    ge "$B" "$BASE_NEED" || { echo "Base: $B ETH on the deploy wallet, need $BASE_NEED"; exit 1; }
  fi
  if [ -z "${HUB:-}" ]; then
    RB=$(read_ balance "$SIGNER" --ether --rpc-url "$REACT_RPC")
    NEED=$(python -I -c "import sys; print(float(sys.argv[1]) + float(sys.argv[2]))" "${HUB_VALUE%ether}" "$REACT_GAS")
    ge "$RB" "$NEED" || { echo "Reactive: $RB REACT on the deploy wallet, need $NEED (seed + gas)"; exit 1; }
  fi

  # ---- 1. Base modules ----
  [ -z "${PM:-}" ] && create "PoolMath (Base)" PM "$BASE_RPC" - src/lib/PoolMath.sol:PoolMath
  check_pm "$PM"
  LINK="src/lib/PoolMath.sol:PoolMath:$PM"
  [ -z "${MT:-}" ] && create "GuardMeter (Base)" MT "$BASE_RPC" - src/GuardMeter.sol:GuardMeter \
    --libraries "$LINK" --constructor-args $NPM $AERO $SUGAR
  [ -z "${EX:-}" ] && create "GuardExt (Base)" EX "$BASE_RPC" - src/GuardExt.sol:GuardExt \
    --libraries "$LINK" --constructor-args $NPM $AERO $PROXY 0x0000000000000000000000000000000000000000 $SUGAR "$MT"
  [ -z "${CP:-}" ] && create "GuardCompound (Base)" CP "$BASE_RPC" - src/GuardCompound.sol:GuardCompound \
    --libraries "$LINK" --constructor-args $NPM $AERO $PROXY 0x0000000000000000000000000000000000000000 $SUGAR "$MT"
  [ -z "${PG:-}" ] && create "PositionGuard implementation (Base)" PG "$BASE_RPC" - src/PositionGuard.sol:PositionGuard \
    --libraries "$LINK" \
    --constructor-args $NPM $AERO $PROXY 0x0000000000000000000000000000000000000000 $SUGAR "$MT" "$EX" "$CP"
  verify GuardMeter.sol/GuardMeter.json "$MT" "$BASE_RPC" "$PM"
  verify GuardExt.sol/GuardExt.json "$EX" "$BASE_RPC" "$PM"
  verify GuardCompound.sol/GuardCompound.json "$CP" "$BASE_RPC" "$PM"
  verify PositionGuard.sol/PositionGuard.json "$PG" "$BASE_RPC" "$PM"
  imm "$MT" "$BASE_RPC" 'npm()(address)' $NPM; imm "$MT" "$BASE_RPC" 'aero()(address)' $AERO; imm "$MT" "$BASE_RPC" 'sugar()(address)' $SUGAR
  for m in "$EX" "$CP" "$PG"; do
    imm "$m" "$BASE_RPC" 'npm()(address)' $NPM; imm "$m" "$BASE_RPC" 'aero()(address)' $AERO
    imm "$m" "$BASE_RPC" 'sugar()(address)' $SUGAR; imm "$m" "$BASE_RPC" 'meter()(address)' "$MT"
  done
  [ "$(lc "$(read_ call "$PG" 'ext()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$EX")" ] || { echo "guard.ext mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$PG" 'ext2()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$CP")" ] || { echo "guard.ext2 mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$PG" 'meter()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$MT")" ] || { echo "guard.meter mismatch"; exit 1; }

  # ---- 2. predict the hub and its timer implementation on Reactive ----
  if [ -z "${HUB_NONCE:-}" ]; then
    HUB_NONCE=$(quiet "$REACT_RPC")
    save HUB_NONCE "$HUB_NONCE"
  fi
  HUB_PRED=$(read_ compute-address "$SIGNER" --nonce "$HUB_NONCE" | awk '{print $NF}')
  TIMER_IMPL=$(read_ compute-address "$HUB_PRED" --nonce 1 | awk '{print $NF}')
  CODEHASH=$(read_ keccak "0x3d602d80600a3d3981f3363d3d373d3d3d363d73$(lc "$TIMER_IMPL" | sed 's/^0x//')5af43d82803e903d91602b57fd5bf3")
  echo "hub will be $HUB_PRED (Reactive nonce $HUB_NONCE), timer implementation $TIMER_IMPL, clone code hash $CODEHASH"
  # the Reactive nonce must still be free before the factory is tied to it
  if [ -z "${FA:-}" ] && ! has_code "$HUB_PRED" "$REACT_RPC"; then
    [ "$(quiet "$REACT_RPC")" = "$HUB_NONCE" ] || { echo "Reactive nonce moved since the prediction and no factory exists yet: start a new state file"; exit 1; }
  fi

  # ---- 3. factory on Base ----
  if [ -z "${FA:-}" ]; then
    FA_NONCE=$(quiet "$BASE_RPC")
    FA_PRED=$(read_ compute-address "$SIGNER" --nonce "$FA_NONCE" | awk '{print $NF}')
    # dry run of the hub's constructor with that factory: a constructor that would revert stops us here, before
    # the factory is committed to the hub's nonce (the factory would otherwise point at a hub that never exists)
    HUB_CODE=$(python -I -c "import json,sys; print(json.load(open(sys.argv[1]))['bytecode']['object'])" out/TimerHub.sol/TimerHub.json)
    HUB_ARGS=$(read_ abi-encode 'c(uint256,address,uint256,uint256,address)' 8453 "$FA_PRED" "$(cast to-wei ${REG_FEE%ether})" "$(cast to-wei ${MIN_START%ether})" $REACT_BRIDGE)
    # raw eth_estimateGas: `cast estimate` sends fields some nodes (and anvil forks of Reactive) reject
    HUB_WEI=$(cast to-hex "$(cast to-wei ${HUB_VALUE%ether})")
    cast rpc eth_estimateGas "{\"from\":\"$SIGNER\",\"value\":\"$HUB_WEI\",\"data\":\"${HUB_CODE}${HUB_ARGS#0x}\"}" --rpc-url "$REACT_RPC" >/dev/null 2>&1 \
      || { echo "the hub's constructor would fail on Reactive now: not deploying the factory"; exit 1; }
    echo "hub constructor dry run on Reactive: ok (factory $FA_PRED)"
  fi
  [ -z "${FA:-}" ] && create "GuardFactory (Base)" FA "$BASE_RPC" "$FA_NONCE" src/v2/GuardFactory.sol:GuardFactory \
    --constructor-args "($PG,$HUB_PRED,$CODEHASH,$WREACT,$BASE_BRIDGE,$KYBER,$(cast to-wei ${MIN_CHECK_RESERVE%ether}),$(cast to-wei ${MIN_REACT%ether}))"
  verify GuardFactory.sol/GuardFactory.json "$FA" "$BASE_RPC"
  [ "$(lc "$(read_ call "$FA" 'HUB()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$HUB_PRED")" ] || { echo "factory.HUB mismatch"; exit 1; }

  # ---- 4. hub on Reactive, at exactly the predicted nonce ----
  if [ -z "${HUB:-}" ] && has_code "$HUB_PRED" "$REACT_RPC"; then
    save HUB "$HUB_PRED"; HUB=$HUB_PRED; echo "TimerHub (Reactive): $HUB (landed in an earlier run, adopted)"
  fi
  if [ -z "${HUB:-}" ]; then
    NOW=$(quiet "$REACT_RPC")
    [ "$NOW" = "$HUB_NONCE" ] || { echo "Reactive nonce moved ($HUB_NONCE -> $NOW) and no hub at $HUB_PRED: this factory can no longer get its hub. The seed was not spent. Start a new state file."; exit 1; }
    create "TimerHub (Reactive)" HUB "$REACT_RPC" "$HUB_NONCE" src/v2/TimerHub.sol:TimerHub --value "$HUB_VALUE" \
      --constructor-args 8453 "$FA" "$(cast to-wei ${REG_FEE%ether})" "$(cast to-wei ${MIN_START%ether})" $REACT_BRIDGE
  fi

  # ---- 5. both sides agree ----
  verify TimerHub.sol/TimerHub.json "$HUB" "$REACT_RPC"
  verify GuardTimer.sol/GuardTimer.json "$TIMER_IMPL" "$REACT_RPC"
  imm "$HUB" "$REACT_RPC" 'originChainId()(uint256)' 8453
  imm "$TIMER_IMPL" "$REACT_RPC" 'originChainId()(uint256)' 8453; imm "$TIMER_IMPL" "$REACT_RPC" 'hub()(address)' "$HUB"
  imm "$TIMER_IMPL" "$REACT_RPC" 'regFee()(uint256)' "$(cast to-wei ${REG_FEE%ether})"
  imm "$TIMER_IMPL" "$REACT_RPC" 'minStart()(uint256)' "$(cast to-wei ${MIN_START%ether})"
  imm "$TIMER_IMPL" "$REACT_RPC" 'bridge()(address)' $REACT_BRIDGE
  imm "$FA" "$BASE_RPC" 'MIN_CHECK_RESERVE()(uint256)' "$(cast to-wei ${MIN_CHECK_RESERVE%ether})"
  imm "$FA" "$BASE_RPC" 'MIN_REACT()(uint256)' "$(cast to-wei ${MIN_REACT%ether})"
  [ "$(lc "$HUB")" = "$(lc "$HUB_PRED")" ] || { echo "hub landed at $HUB, factory expects $HUB_PRED"; exit 1; }
  [ "$(lc "$(read_ call "$HUB" 'implementation()(address)' --rpc-url "$REACT_RPC")")" = "$(lc "$TIMER_IMPL")" ] || { echo "timer implementation mismatch"; exit 1; }
  H1=$(read_ call "$HUB" 'timerCodeHash()(bytes32)' --rpc-url "$REACT_RPC")
  H2=$(read_ call "$FA" 'TIMER_CODEHASH()(bytes32)' --rpc-url "$BASE_RPC")
  [ "$H1" = "$H2" ] && [ "$H1" = "$CODEHASH" ] || { echo "code hash mismatch"; exit 1; }
  SAMPLE=0x000000000000000000000000000000000000dEaD
  T1=$(read_ call "$HUB" 'timerAddress(address)(address)' $SAMPLE --rpc-url "$REACT_RPC")
  T2=$(read_ call "$FA" 'timerAddress(address)(address)' $SAMPLE --rpc-url "$BASE_RPC")
  [ "$(lc "$T1")" = "$(lc "$T2")" ] || { echo "timer address mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$HUB" 'factory()(address)' --rpc-url "$REACT_RPC")")" = "$(lc "$FA")" ] || { echo "hub.factory mismatch"; exit 1; }

  # ---- 6. the hub can pay for the first clock; the factory holds what it should ----
  [ "$(read_ call $SYSTEM 'debt(address)(uint256)' "$HUB" --rpc-url "$REACT_RPC" | awk '{print $1}')" = "0" ] || { echo "hub owes Reactive: not ready"; exit 1; }
  HB=$(read_ balance "$HUB" --ether --rpc-url "$REACT_RPC")
  ge "$HB" "$HUB_LEAST" || { echo "hub holds $HB REACT, needs at least $HUB_LEAST"; exit 1; }
  [ "$(lc "$(read_ call "$FA" 'IMPLEMENTATION()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$PG")" ] || { echo "factory.IMPLEMENTATION mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$FA" 'ROUTER()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$KYBER")" ] || { echo "factory.ROUTER mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$FA" 'REACT()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$WREACT")" ] || { echo "factory.REACT mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$FA" 'BRIDGE()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$BASE_BRIDGE")" ] || { echo "factory.BRIDGE mismatch"; exit 1; }
  echo "v2 live: factory $FA (Base), hub $HUB (Reactive, $HB REACT, no debt). Both sides agree on every clock address."
  ;;
status)
  echo "deploy wallet $SIGNER"
  echo "  Base ETH:       $(read_ balance "$SIGNER" --ether --rpc-url "$BASE_RPC")"
  echo "  Reactive REACT: $(read_ balance "$SIGNER" --ether --rpc-url "$REACT_RPC")"
  for v in PM MT EX CP PG FA; do echo "  $v (Base): ${!v:-not yet}"; done
  echo "  HUB (Reactive): ${HUB:-not yet}"
  if [ -n "${HUB:-}" ]; then
    echo "  hub REACT: $(read_ balance "$HUB" --ether --rpc-url "$REACT_RPC"), debt: $(read_ call $SYSTEM 'debt(address)(uint256)' "$HUB" --rpc-url "$REACT_RPC"), clocks made: $(read_ call "$HUB" 'timerCount()(uint256)' --rpc-url "$REACT_RPC")"
  fi
  ;;
*) echo "usage: $0 deploy | status"; exit 1 ;;
esac
