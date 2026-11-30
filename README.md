# LP Guard

A guard for concentrated liquidity positions on Aero (Slipstream) on Base, run by a clock on
[Reactive Network](https://reactive.network). No bot, no server, no keys.

You put USDC (or WETH) in. The guard opens a position in the pool of the pair that has been
paying the most, stakes it so it earns AERO, and from then on Reactive wakes it up on its own:

- **every hour** it checks the price. If the price leaves your range and stays out for longer
  than your grace period (3 h by default), the guard closes the position;
- **once a day** it reviews the position against simply holding the two coins. If the position is
  behind holding by more than your limit (3% by default), or the pool pays less a day than its
  price swings cost, the guard closes it;
- after a close, with re-entry on (an option at entry), the coins are swapped into USDC and
  **parked inside the guard** until a pool of the same pair pays again, then the guard opens a new
  position by itself. With re-entry off, everything goes straight to the owner's wallet;
- **the owner can take everything back at any time**: the position, or the parked USDC.

Built for the Reactive Omni Buildathon, track "Set It and Forget It".

**Why I built it.** I hold AERO and I provided liquidity on Aero by hand. A position that drifts
out of range stops earning and quietly loses against just holding the coins, and I only noticed
when I happened to look. I wanted something I would keep switched on myself: it watches every
hour, decides every day, and only ever pays me.

**Status: v1.2 live on Base and Reactive mainnet since 26 Nov 2026. Not audited. Use small amounts.**

Page: https://araxis33.github.io/lp-guard/ · What is on chain and what is not: [STATUS.md](STATUS.md)

## Mainnet contracts (v1.2)

| Contract | Chain | Address |
|---|---|---|
| `PositionGuard` | Base 8453 | `0x6D8515f34F020b5D274B5B08b2322Ae41E0b5E85` |
| `GuardExt` (owner functions, reached through the guard's fallback) | Base 8453 | `0xc3947bD337ba350fB6393b83BA8dF3d3fC57ef39` |
| `GuardMeter` (pool pay and price snapshots) | Base 8453 | `0xDe2F195DfBe40b903a72a6e791515079b27d93ea` |
| `PoolMath` (library) | Base 8453 | `0x692e061A6Cc574cEf3b64bAed4F0f4F1D335d03b` |
| `GuardReactive` (the clock) | Reactive 1597 | `0xAC3987961BD8e05b707D984023014Af6F4260bac` |

All five are verified with an exact match on [Sourcify](https://sourcify.dev) from the deployed v1.2
source (commit `016d379`): [PositionGuard](https://repo.sourcify.dev/8453/0x6D8515f34F020b5D274B5B08b2322Ae41E0b5E85),
[GuardExt](https://repo.sourcify.dev/8453/0xc3947bD337ba350fB6393b83BA8dF3d3fC57ef39),
[GuardMeter](https://repo.sourcify.dev/8453/0xDe2F195DfBe40b903a72a6e791515079b27d93ea),
[PoolMath](https://repo.sourcify.dev/8453/0x692e061A6Cc574cEf3b64bAed4F0f4F1D335d03b),
[GuardReactive](https://repo.sourcify.dev/1597/0xAC3987961BD8e05b707D984023014Af6F4260bac)
(Reactscan shows this source in the contract's Code tab).

`GuardReactive` subscribes to Reactive's `Cron1000` event (about every 17 minutes). When an hour has
passed it emits `CheckRequested` and asks the guard on Base for the hourly check; once a day it emits
`ReviewRequested` and asks for the daily review. It does not listen to swaps, so a busy pool does not
burn REACT: in practice it spends about 1.35 REACT a day. Its deployer can stop the clock, point it at
a new guard and take back the REACT it holds.

Retired: v1.1 `PositionGuard` `0x426B54428325Cc674a7f97D435CB0Dff160C01Dd` (no positions left),
v1.0 `PositionGuard` `0x249f0A7145Fa806F64DdeE142b7F8453152b2f15` and `GuardReactive`
`0x339c03A3De7d128C2b04ee54A90f5bD285fBc7e8`.

## Full loops on mainnet

Position #5069066, WETH/USDC on Aero, 0.00608 WETH (about $10) put in by the owner with `open`; the guard swapped half into USDC itself. Every callback
below was sent by the clock on Reactive; nobody signed anything on Base.

| # | What happened | Reactive (1597) | Base (8453) |
|---|---|---|---|
| 0 | 26 Nov 14:37 UTC: 0.00608 WETH in, the guard swaps half into USDC, opens and stakes the position | — | `Deposited` [0xfc31734a…3bceb](https://basescan.org/tx/0xfc31734ac30385a31c1acde708687eab573028f0da21d371e04da2400ed3bceb) |
| 1 | 26 Nov 21:49 UTC: first daily review. Hold $9.8948, position $9.8939, AERO $0.0116, stays open | — | `Reviewed` [0x2743f90a…04dd9](https://basescan.org/tx/0x2743f90a53375cc801c37d369c3f72b96d477673b76a1b69ad5ace343e904dd9) |
| 2 | 27 Nov 15:19 UTC: hourly check, 30-min average price left the range (tick −202221), grace clock starts | `CheckRequested` [0x81d47399…cb087](https://reactscan.net/tx/0x81d47399c55322a08ae5522f3f3389e6e61815779040df2b5ea77a40780cb087) | `WentOut` [0xd133a4e1…3a5a0](https://basescan.org/tx/0xd133a4e1894dc9b38ec5f315bc68c4efb152538a00bdb56e8cfd5dbc1a23a5a0) |
| 3 | 27 Nov 16:25 UTC: hourly check, average price back in range (tick −202114) before the grace period ran out, clock reset | `CheckRequested` [0x8f715ed5…98d85](https://reactscan.net/tx/0x8f715ed5db46455abbcb14eb5e237a53574ea501306dfe170a0afd81e0098d85) | `CameBack` [0x38bb1032…3b6f8](https://basescan.org/tx/0x38bb1032333844ec89fbcd4ad7e53999742b08e1e92dc5a5c198abf43d03b6f8) |
| 4 | 27 Nov 21:51 UTC: daily review. The pool paid about 1.01% a day less than its price swings cost, so the guard closed the position, swapped into USDC and parked 9.72 USDC for the owner | `ReviewRequested` [0x96dfd58a…9d2fe](https://reactscan.net/tx/0x96dfd58a3056af87ca27bffe48209764e73ae7f586c59ee5d4b2b721af29d2fe) | `NetExitDue`, `Reviewed(closed=true)`, `Closed`, `Parked` [0x124b184d…d881f](https://basescan.org/tx/0x124b184d8a7d09665f5584bed8b2f230781805c3120f4eefe2f7fc18d9ad881f) |

How to read a row: the source event of every hourly and daily loop is Reactive's own system
`Cron1000` event, which the deploy script subscribes `GuardReactive` to (no event on Base starts
it). On a tick when an hour or a day has passed, `GuardReactive` emits `CheckRequested` or
`ReviewRequested` in the Reactive transaction shown and, in the same transaction, sends the
callback that lands on Base about 2 seconds later (a review goes first and resets the hourly timer). Rows 0 and 1 have
no Reactive column: row 0 is the owner's own deposit, and the Reactive request of row 1 is not
listed here.

The 9.72 USDC are still parked (30 Nov). On 29 Nov 22:12 UTC both WETH/USDC pools paid less than
the 0.1%/day floor, so the count of two readings 20 h apart started over; on 30 Nov 12:40 UTC
CL100 pays +0.66%/day (a reading at that moment). If the next two daily reviews, at least 20 h
apart, both pick CL100, the guard goes back in around 1 Dec 22:12 UTC or later. Live state: [STATUS.md](STATUS.md).

Earlier, v1.1 closed a position by itself after 3.5 h out of range and sent the coins and AERO
straight to the owner: `WentOut`
[0x53c85dac…b192](https://basescan.org/tx/0x53c85daca1712ef873dea072b92a69d03a32070fe97ae6e3504cd6a15361b192),
`Closed` [0x2c9e109b…e97b](https://basescan.org/tx/0x2c9e109bce994c487da982138acdd593f079fe258b5dc0e8f2f9159ef641e97b).

## How it works

```
Reactive Network                         Base
┌──────────────────┐ Cron1000 (~17 min)
│ GuardReactive    │◄──── system
│ hour passed?     │── CheckRequested ──► PositionGuard.check()
│ day passed?      │── ReviewRequested ─► PositionGuard.review()
└──────────────────┘                        │
                                            ├─ snapshots of price and pool pay (GuardMeter)
                                            ├─ out of range longer than grace → close
                                            ├─ behind holding > limit, or pays < swings → close
                                            ├─ close → swap to USDC → Parked (re-entry on) or to the owner
                                            └─ parked + a pool of the pair pays again → re-enter
```

1. **Entry.** `open` (through the page) takes USDC or WETH, picks the pool of the pair that earned
   the most net of price swings in the last readings, opens a position around the current price and
   stakes it in the pool's gauge. `deposit` takes a position NFT you already have.
2. **Hourly check.** Records price and pay snapshots, starts or resets the out-of-range clock, and
   closes once the price has stayed out for longer than the owner's grace period.
3. **Daily review.** Values the position and the AERO earned against holding the original coins,
   measures the pool's pay against the cost of its price swings, and closes when the owner's limits
   are crossed. A close waits if the current price is far from its average (`CloseDeferred`), so a
   single pushed block cannot force a bad exit.
4. **Parking and re-entry** (if the owner turned re-entry on). A close swaps into USDC and parks it for the owner.
   The guard re-enters by itself only after two readings at least 20 h apart show a pool of the pair
   paying again.

## Who can do what

- **The owner** can take the position back untouched (`withdraw`), close it now (`close`), take the
  parked USDC (`takeParked`) and change the limits (`setMaxLoss`, `setNetExit`) at any time.
- **The Reactive clock** can only ask for the check and the review. Every close pays only the owner
  or parks for the owner. It can never send funds anywhere else.
- **Nobody else** can do anything with a position.

## Run it yourself

**Use the deployed guard (no setup).** You need a wallet on Base with a little ETH for gas and
some USDC or WETH.

1. Open the [page](https://araxis33.github.io/lp-guard/) and connect the wallet on Base.
2. Choose to pay with USDC or WETH, choose the pair (WETH/USDC on Aero) and type an amount; the
   page says the smallest amount it accepts. The guard picks the pool of the pair itself, and the
   page turns re-entry on.
3. Sign the approval if the wallet asks, then sign `open`. The page then asks for one more
   signature, the exit rule (`setNetExit`: close when the pool's daily net return, pay minus price
   swings, falls below −0.10%). If you skip it, the position is still
   guarded and the page shows a button to set the rule later.
4. The position appears with its status: in range or not, the daily review result, and, after an
   automatic close, the parked coins with a **Take the coins back** button.
5. Watch the guard work on its own: your position's events (`WentOut`, `CameBack`, `Reviewed`,
   `Closed`, `Parked`) show up on the guard's
   [event log](https://basescan.org/address/0x6D8515f34F020b5D274B5B08b2322Ae41E0b5E85#events).
   Whether it closes depends on the market; to see a close on demand, run the fork tests below.

**Deploy your own copy.** Needs Bash (Git Bash on Windows), [Foundry](https://book.getfoundry.sh)
and a deploy-only wallet with ETH on Base and REACT on Reactive (beyond the amounts below, a little
for gas on both chains).

```shell
git clone https://github.com/araxis33/lp-guard && cd lp-guard
git checkout 016d379        # the v1.2 that is live; main also has the v1.3 module and deploys it
git submodule update --init --recursive   # forge-std and reactive-lib-omni

cat > .env.live <<'EOF'
LIVE_PRIVATE_KEY=0x...      # deploy-only wallet
LIVE_ADDRESS=0x...          # the address of that same key
RX_VALUE=20ether            # REACT left on GuardReactive for the clock
CB_VALUE=0.0005ether        # ETH deposited for callbacks on Base
EOF

script/live.sh deploy       # GuardReactive on Reactive, then PoolMath, GuardMeter, GuardExt, PositionGuard on Base
script/live.sh status       # clock, REACT left, debts, callback reserve, positions
```

When you are done with it:

```shell
script/live.sh stop              # stop the clock (no more ticks, no more REACT spent)
script/live.sh withdraw 5ether   # take 5 REACT back from the clock
```

`RX_VALUE` and `CB_VALUE` must be set for every command (the script reads them first); putting them
in `.env.live` does that. `BASE_RPC` and `REACT_RPC` override the public RPCs. `deploy` wires the
contracts together, funds the callback reserve and starts the clock, and saves every address in the
state file (`STATE`, default `.live-state`), so a rerun continues where it stopped. Use a new state
file for every new deployment. If a transaction lands but the script dies before saving its
address, add the address to the state file by hand (`RX=`, `PM=`, `MT=`, `EX=`, `PG=`) before
running again. To use your own guard from the page, serve `web/` locally
(`python -m http.server 8000 --directory web`) and change `CFG.guard` in `web/index.html` to your
`PositionGuard`.

## Tests

```shell
BASE_RPC_URL=https://base-rpc.publicnode.com forge test --threads 1
```

On `main`: 121 tests, the v1.2 suites, the v1.3 compounding module and the two live-contract exit tests below. The fork suites pin block 56,197,000; `FORK_BLOCK=<n>` runs them on any other block (price moves in the tests are set in ticks, so they mean the same however deep the pool is). `test/GuardReactive.t.sol` covers the clock. The `*.fork.t.sol` suites run against a fork
of Base with real Aero pools and gauges: entry and pool choice (`Pay`, `Price`), the hourly check
(`Check`, `Loss`), the daily review and moves (`Review`, `Move`), parking and re-entry (`Park`), a
full lifecycle (`Lifecycle`), and the v1.3 compounding module (`Compound`). A public RPC rate-limits
the fork tests; run with `--threads 1` or rerun the failed ones with `--rerun`.

`test/LiveExit.fork.t.sol` runs against the contracts that are live (forks of Base and Reactive at
the latest blocks, `BASE_RPC` / `REACT_RPC`; pin with `LIVE_BLOCK` / `REACT_BLOCK`; nothing is sent):
the owner of position 5069066 takes the parked coins back from the live guard, exactly the amounts
in its `Unparked` event, a stranger cannot, and nothing can be taken twice; the deployer stops the
live clock (the test checks the `unsubscribe` call to Reactive's system contract and the cleared
clock) and takes REACT back, and a stranger cannot. The parked-coins test holds only while the
coins are still parked; after re-entry, pin a block before it. These owner exits have not been run on mainnet: the parked coins
are still the owner's live position.

## Known limits

- Not audited. Small amounts only.
- An NFT sent to the guard with a plain `transferFrom` (not through `deposit`) has no owner on
  record. Always use the page or `deposit`.
- The exit swap into USDC runs with its own gas budget and can fail when the price is being pushed
  (`ExitSwapFailed`); the two coins are then parked as they are.
- A pool needs swaps for its pay and price readings to move; a quiet pool is measured slowly.
- Re-entry needs two daily readings in a row above the floor: one day below it starts the count
  over, so parked coins can wait several days for a pool that pays only on and off.

## Next (in the repo, not deployed)

v1.3 adds `GuardCompound`: during the hourly check, at most once every 20 h and only above the
owner's threshold, it claims AERO, swaps it into the pair and adds it back to the position. It is
code and fork tests only; the live guard stays on v1.2 for the buildathon.

## Testnet proof (12 Nov 2026)

The first round trip ran on Ethereum Sepolia with Lasna as the Reactive testnet: the position was
closed 96 seconds after the price left the range, with a 60 second grace period, for 0.062 lREACT.
`GuardReactive` (Lasna) `0x4c4c214e0F5Cce22bcC8845943813A6f5BFA7A78`, `ProbeGuard` (Sepolia)
`0x89e1475F89130288d34e9233EcFc4b5f82970F06`, triggering swap
`0xb2528f6edaac91170407c87d6f7004a448ef96731bc11139c9451b8edde7822a`. Repeat with
`script/probe.sh fund 0.03ether`, `deploy`, `run`.

## License

MIT
