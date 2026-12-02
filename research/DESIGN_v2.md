# Pool Guard v2 — anyone can use it, everyone pays for themselves (design, 01.12.2026)

Owner's decisions 01.12: a working product for anyone, not a demo; every user pays for their own checks, we pay
for nobody (our own money only for the live demo to the judges); two doors on deftools.xyz/guard.html:
"start a new position" and "protect a position I already have"; take from Revert: a check budget with the rest
returned, position analytics, AERO auto-compound, plus an optional exit at a price. Contest deadline 05.12 22:00
Moldova (submission), live small-sum tests before. Pattern: Shield v2 (factory + per-user vault + ownerless hub
with paid checks), which passed 2 Codex rounds and 62 tests on 01.12 (~/projects/shield).

## Limits of v1.2 found in code (why v2)
1. `MAX_LISTED = 4` positions for ALL users together (one Reactive callback per hour handles `MAX_CHECK = 2`,
   the daily one `MAX_REVIEW = 2`). Live now: 1 of 4 taken.
2. The clock (GuardReactive) is funded by us and has a deployer who can stop it / take its REACT.
3. Base-side callback gas is paid from one shared ETH balance on the guard: users pay for each other.
4. Cost per position, measured on mainnet receipts: hourly check 413k–455k gas, daily review 908k, a close
   with swap 1.99M; at 0.006 gwei that is ~$0.11/day per position with hourly checks. Not shown to users.
5. Page offers 2 pairs; the contract takes any Aero Slipstream pool (pricePool needed to value AERO).
6. Only Aero Slipstream on Base. Close may wait while spot is > MAX_SPOT_DEVIATION (100 ticks) from the 30-min TWAP.
7. Not audited. Slither 0.11.6 on v1.2: 202 flags; hand-checked: reentrancy flags are self-calls under `lock`,
   `_compound` "uninitialized" is written by GuardCompound via delegatecall (false positive), one real nit:
   unchecked `aero.transfer` in `_unstake`.
8. PositionGuard runtime 23,339 bytes (limit 24,576): a factory cannot embed its creation code -> clones.

## Architecture
### GuardFactory (Base, no owner, no fees, holds nothing after a call)
- Immutable: PositionGuard implementation (clone target), shared ext/ext2/meter, NPM, AERO, sugar, callback proxy,
  HUB (Reactive address), Kyber router, Reactive bridge, REACT token, MIN_CHECK_RESERVE.
- `create(uint32 checkEvery, bytes swapData, uint256 minReact) payable returns (address guard)`:
  one guard per user (`guardOf[msg.sender]`), EIP-1167 clone of the implementation, `initialize(owner)`;
  splits msg.value into (a) the guard's callback reserve on Base -> `proxy.depositTo(guard)`, (b) ETH swapped to
  REACT on the fixed Kyber router (page-built calldata, recipient = factory, balance delta >= minReact),
  REACT bridged to HUB, (c) bridge fee. Emits `GuardCreated(owner, guard, reactBridged, checkEvery)`.
- `fundChecks(guard, swapData, minReact) payable` (anyone): more callback reserve + more REACT; emits
  `ChecksFunded(guard, payer, reactBridged)`.
- Alternative to check (Codex): REACT path optional at first — hub REACT funded per user is the point (we pay
  for nobody), so it stays in create, but the page must quote it before signing.

### PositionGuard clone (one per user; v1.2 logic kept)
- Owner = the user only (positions of others never land here: no shared coins, no shared ETH).
- Keeps every v1.2 rule: hourly range check on 30-min TWAP with grace, daily review vs holding (AERO counted),
  net-pay exit, best pool of the pair + move, park and re-enter, swap to USDC on close, take back any time.
- Changes:
  a. `initialize(owner)` once (clone), all owner functions `onlyOwner` (simpler than per-position owner checks;
     keep per-position records as they are).
  b. `MAX_LISTED` per user, raised from 4 to what one callback can serve within its gas (measure: check of N
     positions under CHECK_GAS; review of N under REVIEW_GAS); if a user needs more, the hub schedules more
     than one callback for that guard per tick (cursor inside the guard).
  c. Price exit (new, from Revert): per position `exitBelow` / `exitAbove` (token1 per token0, as a tick on the
     30-min TWAP); hourly check closes when crossed; same swap-to-USDC path as other closes.
  d. AERO auto-compound (GuardCompound, already in code since v1.3): exposed on the page as an option.
  e. `checkEvery` chosen by the owner (1 h / 2 h / 4 h), stored, emitted (`CheckEverySet`) for the hub.
  f. Callback budget: checked 01.12 in lib/reactive-lib-omni AbstractPayer.sol:51-75 — the proxy pulls ETH from
     the callback contract itself (`pay(amount)` onlyServiceProvider, `_coverDebt()`); IPayable has no withdraw.
     So the reserve is simply ETH held by the user's own clone: `topUpChecks()` = send ETH to it; the owner can
     `withdrawReserve(amount)` at any time after `_coverDebt()` — the unused rest always comes back.
     (factory then sends part (a) as plain ETH to the clone, not `depositTo`.)
  g. Fix Slither nit: checked AERO transfer.
- Callback sender check: callbacks only from HUB (rvm id) via the proxy, as in v1.2 / Shield v2.

### GuardHub (Reactive, NO owner — Shield v2 D1–D5)
- Subscribes in the constructor to Cron and to factory events on Base (`GuardCreated`, `ChecksFunded`) and to each
  registered guard's `CheckEverySet`, `Retired`.
- Per guard: `checksLeft` (credited only from authenticated factory events: reactBridged / REACT_PER_CHECK),
  `checkEvery`, `nextCheck`, `nextReview` (24 h).
- On a Cron tick: bounded round-robin with a persistent cursor, at most MAX_PER_TICK callbacks (reactive tx cap
  900k gas), only due guards with checksLeft > 0; review instead of check when the review is due.
- receive() accepts REACT and covers debt; public `coverDebt()`. Nobody can stop it or take its REACT.

## Owner 01.12: no separate "create" step for the user
The user never "creates" anything: the page says "Put money in" / "Protect my position". The factory must do
setup + action in ONE transaction: `openFor(OpenParams, checkEvery, swapData, minReact) payable` (clone if the
caller has no guard, fund its reserve + REACT, pull the coin approved to the FACTORY, call `open` on the clone
for the caller) and `depositFor(tokenId, ..., checkEvery, swapData, minReact) payable` (NFT approved to the
factory, moved into the clone, `deposit` for the caller). Second time: same calls, the existing guard is used.
Codex: check that acting "for the caller" through the factory cannot be abused (only msg.sender's own guard,
only msg.sender's own coins/NFT).

## Two doors on the page
1. New position: create my guard (if none) -> approve coin to my guard -> `open` -> `setNetExit` (optional) ->
   options (price exit, compound, keep coins after close). `wallet_sendCalls` batch where supported.
2. Protect a position I already have: list the wallet's Aero Slipstream NFTs (NPM balanceOf/tokenOfOwnerByIndex),
   show only those the guard can take (pool has a gauge, AERO priceable via a pool with one of the pair's tokens),
   create guard if none -> approve NFT to my guard -> `deposit(tokenId, stake=true, grace)`.
Both doors show before signing: what it costs per month at the chosen frequency (measured gas x live gas price +
REACT per check), what the deposit buys (days of checks), and that the rest of the Base reserve comes back (if 5f holds).

## What I must measure before code (fork + docs)
- REACT cost per callback request on Reactive and the hub tx gas per callback (sets MAX_PER_TICK, REACT_PER_CHECK).
- Gas of check/review for N positions in one guard (sets per-user cap and CHECK_GAS/REVIEW_GAS).
- Clone + initialize gas; full create() gas; whether the callback proxy lets a contract withdraw unused reserve.
- That ext/ext2 `self` checks and AbstractCallback immutables work through a clone (delegatecall chain).

## Questions for Codex
1. Clone (EIP-1167) of PositionGuard with shared ext/ext2 via its fallback: any storage/immutable/`address(this)`
   trap (GuardExt `self` guard, AbstractCallback rvm id/sender, `lock`)? Better: clones-with-immutable-args?
2. Per-user guard vs one shared guard with per-position budgets: which is safer and simpler for a 3-day build?
3. Hub: ownerless risks (spam guards burning shared REACT — mitigated by per-guard checksLeft?), cursor fairness,
   900k cap, a guard whose Base reserve ran out (debt blocks only that recipient?).
4. Price-exit rule on TWAP: manipulation, interaction with grace and MAX_SPOT_DEVIATION.
5. Deposit of an existing NFT: which pools must be rejected up front (no gauge, no AERO price route, killed gauge)?
6. What is missing for a stranger to trust it and for judges to test it from all sides (events, views, docs)?
Owner's standing instruction to Codex: no fluff — only a working tool with concrete use and money.

## Round 1 Codex (01.12 ~23:00) -> owner's decisions and the timer answer
Codex: per-user guard clone = right; shared hub breaks "everyone pays for themselves" (Cron + event reactions billed
to the hub even when empty; checksLeft credited at bridge submission, before delivery; hub debt stops everyone);
recommends a per-user Reactive timer; suggested cutting to 1 NFT/clone, 2 pairs, no compound/move/re-entry.
Owner 01.12 ~23:10: no "create" step and no "own guard" wording on the page; keep move + re-entry (that is what
makes it different from Revert), compound as the user's option; pools: any Aero Slipstream pool that passes
on-chain checks, not 2 pairs; "решай вопросы и дыры".
Decisions:
- ONE CLONE PER POSITION (not per user): a user with 3 positions has 3 clones, each with its own ETH reserve and
  own timer. Removes Codex's multi-position gas/cursor concern with no feature loss.
- Pools: any canonical Aero Slipstream pool with a live gauge, minimum liquidity, enough TWAP history and an
  AERO price route via a pool of AERO with one of the pair's tokens; checked on-chain in the clone before taking
  coins/NFT; the page shows the reason before any signature.
- Move, re-entry, compound kept; worst-case gas of each measured through the real proxy on a fork; compound off
  by default.

## Per-user timer without the user ever touching Reactive (docs read 01.12 ~23:15)
dev.reactive.network/reactive-contracts: "react() can do anything an ordinary function can, including
subscribing, unsubscribing, and requesting callbacks. It's a normal transaction on Reactive Network."
dev.reactive.network/economy: every reactive contract pays its own fees from its reserves/balance (AbstractPayer
pay()); "Execution stops whenever debt is greater than zero" — per contract, so one user's empty timer stops
only that user. Cron events: Cron1000 (~17 min), Cron10000 (~3 h); every tick is billed.
Design:
- TimerHub on Reactive (no owner) subscribes only to factory `GuardCreated(guard, owner, checkEvery)` on Base.
  On it: `new GuardTimer{salt: bytes32(guard)}(guard, checkEvery)` (CREATE2) — deterministic address.
- The page bridges the user's REACT DIRECTLY TO THE PREDICTED TIMER ADDRESS (Reactive bridge
  `bridge(uniq, recipient, amount)`, recipient = predicted timer). The REACT sits on that address and becomes
  the timer's own balance when it is deployed. No crediting, no shared pool, no "credit before delivery":
  the timer spends only what its own user sent. A late or rejected bridge only delays that user's own timer.
- The timer constructor pays the hub a fixed registration fee from its balance (covers the hub's react() for
  this registration) and subscribes to Cron; if its balance is below fee + minimum, it does not subscribe and
  exposes `start()` (anyone) for after the REACT arrives -> must verify who can call it without touching
  Reactive (option: the hub also subscribes to the bridge's delivery event for that recipient and calls start).
- Timer: no owner; stops itself (unsubscribe) when the guard emits `Retired`; leftover REACT -> can it be sent
  back to the user on Base? (bridge back from Reactive: verify) else documented as spent.
To verify before code: (1) CREATE2 deploy inside react() within the 900k cap (size of GuardTimer);
(2) the Reactive bridge delivers native REACT to a code-less address on Reactive (and what event it emits there);
(3) REACT per day of one timer at Cron1000 with an hourly check (v1 clock: ~1.35 REACT/day ≈ $0.002);
(4) bridging back leftover REACT to Base.

## Checked 02.12 ~13:00 (sources read, no money spent)
- Reactive-side bridge (Base route) `0xCAe30c6Ca71E830bE6370d110758e76fB9e44D9B` (Sourcify 1597, src/ReactiveBridge.sol;
  addresses from dev.reactive.network/addresses). Delivery to Reactive = `deliver(...)` callback ->
  `payable(recipient).call{value: amount - fee}("")` -> `Delivered`, else `Failed` (also if the bridge lacks balance).
  => A CODE-LESS recipient (predicted timer address) receives REACT by plain EVM rules. A deployed recipient's
  receive() must not revert. Open: what happens to a `Failed` message (retry/return) — read before relying on it.
- Way back: Reactive `bridge(uint256 uniqueish, address recipient) payable` (amount = msg.value, sender = msg.sender)
  -> wrapped REACT minted/sent on Base. So a timer can return its leftover to the owner on Base itself.
- CORRECTED 02.12: the "ReactVM trap" holds only for the OLD lib (vmOnly + emit Callback, as ReactiveBridge uses).
  Our contracts use lib/reactive-lib-omni: react() is `onlySystem`, runs on the Reactive Network state and can call
  SYSTEM.subscribe / requestCallbackV_1_0 (ShieldHub and live GuardReactive do). So CREATE2 inside react() deploys on
  the network, as the docs say. Still to measure live: gas of CREATE2 of the timer inside react() vs the reactive
  tx cap, and REACT billed to the hub for that reaction -> the timer constructor repays the hub (registration fee).
- Live reads 02.12 12:50: v1.2 clock 8.94 REACT (11.32 on 30.11 -> ~1.2/day), guard callback reserve on proxy
  0.000608 ETH, deploy wallet 0.000085 ETH (Base) / 11.36 REACT (Reactive). Reactive gas price 100 gwei, Base 0.006 gwei.
- NOTE: `script/live.sh status` without STATE=.live-state-v12 reads the retired v1.0 clock and fails.
