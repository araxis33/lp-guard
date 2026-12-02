#!/usr/bin/env bash
# Live deploy of lp-guard v2: one guard per position, made by GuardFactory on Base (8453), each with its own clock
# (a GuardTimer clone) deployed by TimerHub on Reactive mainnet (1597) when the factory announces the guard.
# Needs .env.live with LIVE_PRIVATE_KEY / LIVE_ADDRESS (the deploy-only wallet: ETH on Base, REACT on Reactive).
# Usage: script/live-v2.sh deploy | status
# Order (the factory and the hub name each other):
#   1. Base: PoolMath, GuardMeter, GuardExt, GuardCompound, PositionGuard (the implementation every guard clones).
#   2. The hub's address on Reactive is predicted from the deploy wallet's Reactive nonce, and the timer
#      implementation's from the hub (nonce 1: it is the first contract the hub creates).
#   3. Base: GuardFactory with that hub and the clone code hash of that timer implementation.
#   4. Reactive: TimerHub for that factory. Refused if the wallet's Reactive nonce moved since step 2.
#   5. Checks: hub at the predicted address, same timer code hash on both sides, same timer address for a sample guard.
# If a deploy transaction lands but the script dies before saving its address, add it to the state file by hand.
set -euo pipefail
cd "$(dirname "$0")/.."
ENV_FILE="${ENV_FILE:-.env.live}"
set -a; . "./$ENV_FILE"; set +a
export PATH="/c/Users/User/tools/foundry:$PATH"
BASE_RPC="${BASE_RPC:-https://mainnet.base.org}"
REACT_RPC="${REACT_RPC:-https://mainnet-rpc.rnk.dev/}"
STATE="${STATE:-.live-state-v2}"

PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068    # Reactive callback proxy on Base mainnet
NPM=0x4857DB576eE0e45F10525eC59527BfD10beeC60b      # Aero Slipstream position manager
AERO=0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee
SUGAR=0x0AD09A66af0154a84e86F761313d02d0abB6edd5     # Aero SugarHelper
WREACT=0xeDAcC73AE9f73235934f72a43388404E4a2C4A24    # REACT on Base
BASE_BRIDGE=0xe68eAD313A33A78E0B00e25aE22800D4455cd5C8
REACT_BRIDGE=0xCAe30c6Ca71E830bE6370d110758e76fB9e44D9B
KYBER=0x6131B5fae19EA4f9D964eAc0408E4408b66337b5     # KyberSwap MetaAggregationRouterV2 (Base)
REG_FEE=0.1ether          # REACT each clock pays the hub back for deploying it
MIN_START=2ether          # REACT a clock needs on hand to switch on
MIN_REACT=5ether          # least REACT the factory buys for a new guard (covers start + fee + the bridge's cut)
MIN_CHECK_RESERVE=0.0001ether  # least ETH a new guard gets for its Base callbacks
HUB_VALUE="${HUB_VALUE:-2ether}"  # REACT the hub starts with (pays for deploying clocks until they pay it back)

touch "$STATE"; . "./$STATE"
save() { echo "$1=$2" >> "$STATE"; }
read_() { local v; v=$(cast "$@") || { echo "read failed: cast $*" >&2; exit 1; }; echo "$v"; }
lc() { echo "$1" | tr 'A-F' 'a-f'; }
ok() { grep -E "^status +1" >/dev/null || { echo "transaction failed"; exit 1; }; }

BASE_ID=$(read_ chain-id --rpc-url "$BASE_RPC"); REACT_ID=$(read_ chain-id --rpc-url "$REACT_RPC")
[ "$BASE_ID" = 8453 ] && [ "$REACT_ID" = 1597 ] || { echo "expected Base 8453 and Reactive 1597, got $BASE_ID / $REACT_ID"; exit 1; }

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
create() { # create <label> <var> forge-create-args...
  local label=$1 var=$2; shift 2
  local addr
  addr=$(forge create --broadcast --private-key "$LIVE_PRIVATE_KEY" "$@" | awk '/Deployed to/{print $3}')
  [ -n "$addr" ] || { echo "$label deploy failed"; exit 1; }
  save "$var" "$addr"; echo "$label: $addr"; eval "$var=$addr"
}

case "${1:-status}" in
deploy)
  # ---- 1. Base modules ----
  [ -z "${PM:-}" ] && create "PoolMath (Base)" PM src/lib/PoolMath.sol:PoolMath --rpc-url "$BASE_RPC"
  check_pm "$PM"
  LINK="src/lib/PoolMath.sol:PoolMath:$PM"
  [ -z "${MT:-}" ] && create "GuardMeter (Base)" MT src/GuardMeter.sol:GuardMeter --rpc-url "$BASE_RPC" \
    --libraries "$LINK" --constructor-args $NPM $AERO $SUGAR
  [ -z "${EX:-}" ] && create "GuardExt (Base)" EX src/GuardExt.sol:GuardExt --rpc-url "$BASE_RPC" \
    --libraries "$LINK" --constructor-args $NPM $AERO $PROXY 0x0000000000000000000000000000000000000000 $SUGAR "$MT"
  [ -z "${CP:-}" ] && create "GuardCompound (Base)" CP src/GuardCompound.sol:GuardCompound --rpc-url "$BASE_RPC" \
    --libraries "$LINK" --constructor-args $NPM $AERO $PROXY 0x0000000000000000000000000000000000000000 $SUGAR "$MT"
  [ -z "${PG:-}" ] && create "PositionGuard implementation (Base)" PG src/PositionGuard.sol:PositionGuard \
    --rpc-url "$BASE_RPC" --libraries "$LINK" \
    --constructor-args $NPM $AERO $PROXY 0x0000000000000000000000000000000000000000 $SUGAR "$MT" "$EX" "$CP"
  [ "$(lc "$(read_ call "$PG" 'ext()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$EX")" ] || { echo "guard.ext mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$PG" 'ext2()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$CP")" ] || { echo "guard.ext2 mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$PG" 'meter()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$MT")" ] || { echo "guard.meter mismatch"; exit 1; }

  # ---- 2. predict the hub and its timer implementation on Reactive ----
  if [ -z "${HUB_NONCE:-}" ]; then
    HUB_NONCE=$(read_ nonce "$LIVE_ADDRESS" --rpc-url "$REACT_RPC")
    save HUB_NONCE "$HUB_NONCE"
  fi
  HUB_PRED=$(read_ compute-address "$LIVE_ADDRESS" --nonce "$HUB_NONCE" | awk '{print $NF}')
  TIMER_IMPL=$(read_ compute-address "$HUB_PRED" --nonce 1 | awk '{print $NF}')
  CODEHASH=$(read_ keccak "0x3d602d80600a3d3981f3363d3d373d3d3d363d73$(lc "$TIMER_IMPL" | sed 's/^0x//')5af43d82803e903d91602b57fd5bf3")
  echo "hub will be $HUB_PRED (Reactive nonce $HUB_NONCE), timer implementation $TIMER_IMPL, clone code hash $CODEHASH"

  # ---- 3. factory on Base ----
  [ -z "${FA:-}" ] && create "GuardFactory (Base)" FA src/v2/GuardFactory.sol:GuardFactory --rpc-url "$BASE_RPC" \
    --constructor-args "($PG,$HUB_PRED,$CODEHASH,$WREACT,$BASE_BRIDGE,$KYBER,$(cast to-wei ${MIN_CHECK_RESERVE%ether}),$(cast to-wei ${MIN_REACT%ether}))"
  [ "$(lc "$(read_ call "$FA" 'HUB()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$HUB_PRED")" ] || { echo "factory.HUB mismatch"; exit 1; }

  # ---- 4. hub on Reactive ----
  if [ -z "${HUB:-}" ]; then
    NOW=$(read_ nonce "$LIVE_ADDRESS" --rpc-url "$REACT_RPC")
    [ "$NOW" = "$HUB_NONCE" ] || { echo "Reactive nonce moved ($HUB_NONCE -> $NOW): the factory points at a hub that can no longer be made. Redeploy the factory (remove FA and HUB_NONCE from $STATE)."; exit 1; }
    create "TimerHub (Reactive)" HUB src/v2/TimerHub.sol:TimerHub --rpc-url "$REACT_RPC" --value "$HUB_VALUE" \
      --constructor-args 8453 "$FA" "$(cast to-wei ${REG_FEE%ether})" "$(cast to-wei ${MIN_START%ether})" $REACT_BRIDGE
  fi

  # ---- 5. both sides agree ----
  [ "$(lc "$HUB")" = "$(lc "$HUB_PRED")" ] || { echo "hub landed at $HUB, factory expects $HUB_PRED"; exit 1; }
  [ "$(lc "$(read_ call "$HUB" 'implementation()(address)' --rpc-url "$REACT_RPC")")" = "$(lc "$TIMER_IMPL")" ] || { echo "timer implementation mismatch"; exit 1; }
  [ "$(read_ call "$HUB" 'timerCodeHash()(bytes32)' --rpc-url "$REACT_RPC")" = "$(read_ call "$FA" 'TIMER_CODEHASH()(bytes32)' --rpc-url "$BASE_RPC")" ] || { echo "code hash mismatch"; exit 1; }
  SAMPLE=0x000000000000000000000000000000000000dEaD
  [ "$(lc "$(read_ call "$HUB" 'timerAddress(address)(address)' $SAMPLE --rpc-url "$REACT_RPC")")" = "$(lc "$(read_ call "$FA" 'timerAddress(address)(address)' $SAMPLE --rpc-url "$BASE_RPC")")" ] || { echo "timer address mismatch"; exit 1; }
  [ "$(lc "$(read_ call "$HUB" 'factory()(address)' --rpc-url "$REACT_RPC")")" = "$(lc "$FA")" ] || { echo "hub.factory mismatch"; exit 1; }
  echo "v2 live: factory $FA (Base), hub $HUB (Reactive). Both sides agree on every clock address."
  ;;
status)
  echo "deploy wallet $LIVE_ADDRESS"
  echo "  Base ETH:       $(read_ balance "$LIVE_ADDRESS" --ether --rpc-url "$BASE_RPC")"
  echo "  Reactive REACT: $(read_ balance "$LIVE_ADDRESS" --ether --rpc-url "$REACT_RPC")"
  for v in PM MT EX CP PG FA; do echo "  $v (Base): ${!v:-not yet}"; done
  echo "  HUB (Reactive): ${HUB:-not yet}"
  if [ -n "${HUB:-}" ]; then
    echo "  hub REACT: $(read_ balance "$HUB" --ether --rpc-url "$REACT_RPC"), clocks made: $(read_ call "$HUB" 'timerCount()(uint256)' --rpc-url "$REACT_RPC")"
  fi
  ;;
*) echo "usage: $0 deploy | status"; exit 1 ;;
esac
