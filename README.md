# LP Guard

LP Guard watches concentrated liquidity positions on Aero Slipstream on Base. Anyone can get their own guard from a factory and their own clock on Reactive. The page has two doors. **Put coins in** (`openFor`) opens and stakes a position. **Protect a position you already have** (`depositFor`) takes an existing Aero Slipstream NFT and stakes it. The ETH you send with either door pays for the guard’s Base callback reserve, buys REACT on Base through KyberSwap, and covers the fee budget for the guard to bridge that REACT to its own clock. No bot, no server, no keys.

**v2 has been live on Base and Reactive mainnet since 3 Dec 2026. Not audited. Use small amounts.** Open the [v2 page](https://araxis33.github.io/lp-guard/v2.html) or the [same page on deftools.xyz](https://deftools.xyz/guard.html). The page tags each transaction with Base Builder Code `bc_mrkwu2m0` using an ERC-8021 calldata suffix. The [v1.2 page](https://araxis33.github.io/lp-guard/) stays available for the v1.2 guard. The latest mainnet evidence is in [STATUS.md](STATUS.md).

Built for the Reactive Omni Buildathon, track “Set It and Forget It”. [Demo video](https://youtu.be/7YHmghQLwGw).

**Why I built it.** I hold AERO and I provided liquidity on Aero by hand. A position that drifts
out of range stops earning and quietly loses against just holding the coins, and I only noticed
when I happened to look. I wanted something I would keep switched on myself: it watches every
hour, decides every day, and only ever pays me.

## Mainnet contracts (v2)

| Contract | Chain | Address | Sourcify verification |
|---|---|---|---|
| `GuardFactory` | Base 8453 | `0x0d24Dfab63977d0604548F49f8B2Ff7e9C49D72e` | [Exact match](https://repo.sourcify.dev/8453/0x0d24Dfab63977d0604548F49f8B2Ff7e9C49D72e) |
| `PositionGuard` implementation | Base 8453 | `0xdd42525a85e5821f7e3722d1cdfb011b140d7936` | [Match](https://repo.sourcify.dev/8453/0xdd42525a85e5821f7e3722d1cdfb011b140d7936) |
| `GuardExt` | Base 8453 | `0x9fb1b63fbbf8a7b8d178aa46cc95f2c16b6a44d0` | [Match](https://repo.sourcify.dev/8453/0x9fb1b63fbbf8a7b8d178aa46cc95f2c16b6a44d0) |
| `GuardCompound` | Base 8453 | `0xca5befa56761cb05ddb566decdb00e125978372f` | [Match](https://repo.sourcify.dev/8453/0xca5befa56761cb05ddb566decdb00e125978372f) |
| `GuardMeter` | Base 8453 | `0xab7ada001d3c4cbb0aad90d422b45f39ea5a7414` | [Match](https://repo.sourcify.dev/8453/0xab7ada001d3c4cbb0aad90d422b45f39ea5a7414) |
| `PoolMath` | Base 8453 | `0xcfa8f4362c67d8843463f8f462aa058d630e6ae2` | [Exact match](https://repo.sourcify.dev/8453/0xcfa8f4362c67d8843463f8f462aa058d630e6ae2) |
| `TimerHub` | Reactive 1597 | `0x426b54428325cc674a7f97d435cb0dff160c01dd` | [Exact match](https://repo.sourcify.dev/1597/0x426b54428325cc674a7f97d435cb0dff160c01dd) |
| `GuardTimer` implementation | Reactive 1597 | `0xB6eF3b5Fd211aE0e8237E4C5F55d3Ab113EaD297` | [Exact match](https://repo.sourcify.dev/1597/0xB6eF3b5Fd211aE0e8237E4C5F55d3Ab113EaD297) |

Mainnet deployments: [GuardFactory on Base](https://basescan.org/tx/0x00df6b05c714b4b6fa8a448987725eb5681197b053d3d4b4e20dd97dad88b9c4), [PositionGuard implementation on Base](https://basescan.org/tx/0xb187b2035d9c4da60c3739e8265cb331b4502bbfa4b6a6577d25f14e2e5e6917), and [TimerHub on Reactive](https://reactscan.net/tx/0x90caf579a76576904469b38d9cffbf1d80ff6161df7128a36a34ea89c276e7b4).

`GuardFactory` uses `CREATE2` to make a minimal clone of `PositionGuard` for the user. `nextGuard` gives the address before deployment so the user can approve that guard. The factory emits `GuardCreated`. `TimerHub` on Reactive subscribes to that event and deploys a `GuardTimer` clone for the new guard. Each clock subscribes to Cron and asks only its own guard for the hourly check or daily review. Anyone can use `fundChecks` to top up a guard’s Base callback reserve and optionally fund its clock with REACT. The page’s top-up flow is not yet shown on chain.

## Full loops on mainnet (v2)

Both doors used Aero’s WETH/USDC CL50 pool `0x4a7af46bc8abc00048c6c7920a1488daf568366c` and gauge `0x46a9dCa72D78366571bE583aa69C1DC16E6889fB` on Base. All rows are from 3 Dec 2026.

| Time (UTC) | What happened | Base transaction | Reactive transaction |
|---|---|---|---|
| 11:30:52 | The owner took 8.917 USDC back from v1.2 with `takeParked`. | [Take parked coins](https://basescan.org/tx/0x87b13b6a04bed7abf241fdeaf955448a807696ca1d711ab86d9e5d15bddbeea8) | — |
| 11:37:18 | The owner approved 10 USDC to the predicted door-1 guard. | [USDC approval](https://basescan.org/tx/0x86918fe04f5e450d408b5124254dfa867b1cc657d1835b93ad3c470964024e45) | — |
| 11:46:59 | The first `openFor` reverted with `QuoteExpired`. The KyberSwap quote had been built before approval. | [Reverted open](https://basescan.org/tx/0x029f80d9b7cefd8da9f55607751eae0d7d0f4d1c5158baaa4dd02087dbb5b86e) | — |
| 11:58:22 | **Door 1.** `openFor` used 10 USDC to open and stake NFT #6294819. The owner sent 0.00022 ETH: 0.0001 for callbacks, 0.0001 for the swap and 0.00002 for the bridge. Base guard `0xBefdE9fA8A841897e66F5DA8E87698D787fD0953` got Reactive clock `0x1E901305E08Fe81f93f7b9c5C9FbD0f920C948b2` with 88.12 REACT. | [Open and stake](https://basescan.org/tx/0x311f9a0e6faf01f91f878c9d7a7f8bc6f51b598908229f5e70d93916935b6532) | [`GuardCreated` → `TimerHub` deploys the clock](https://reactscan.net/tx/0xadfc12be44f64b259ead8ce8dbd3815c8e428daee05319f6847e56ccb819eb7f) |
| 13:00:07 | **By the clock.** The first `checkByReactive` callback found the position in range. The guard paid the proxy 0.000006 ETH and had zero debt. | [Hourly check](https://basescan.org/tx/0xc83b0238a7c05d37c7ccc67fab513c8340124986702e1f9fc38079b8b9f5e115) | [Cron → callback request](https://reactscan.net/tx/0x704b79e837091c6cbcb88416756068c3c711632c83da4985ab0b1399d3cbdf80) |
| 15:04:27 | The owner withdrew NFT #6294819. The guard retired, its clock stopped and sent REACT back. The clock had 0.08 REACT left on Reactive. | [Withdraw NFT](https://basescan.org/tx/0x35265a7665666800fa08288a3e3b7d2e60bbf241fbff5e4c03db810c66555389) | — |
| 15:08:38 | The owner withdrew 0.000291129472087988 ETH of free callback reserve. | [Withdraw reserve](https://basescan.org/tx/0xb908f2884f217e0b87e1ae272ad6f634b910fb800d7fdfbdb37235d2ade5eba9) | — |
| 15:22:54 | The owner approved NFT #6294819 to the predicted door-2 guard. | [NFT approval](https://basescan.org/tx/0xc24b543dce98511181a3f41465182e0477e249bc247b070791d3d730e067660a) | — |
| 15:23:06 | **Door 2.** `depositFor` staked the existing NFT. The owner sent 0.00035 ETH: 0.0002 for callbacks, 0.0001 for the swap and 0.00005 for the bridge. The page fetched the quote after approval, and its timestamp was 9 seconds before the block. Base guard `0xBf50AFb599810899f1852C278eE98eF4Bd1077d3` got Reactive clock `0x01fc21f30F7d39Efad6Cf8ee2EB0BeE44adeff14` with 94.20 REACT. | [Deposit and stake](https://basescan.org/tx/0x1a43d3806267a35a72dcdf2a829e2698ab64140bb37d628bdbed58b7d44bbd59) | [`GuardCreated` → `TimerHub` deploys the clock](https://reactscan.net/tx/0xa36f348d8e88820cd246944a8f68947929ef9f9af7695d5ab5f0ad6e527d3761) |
| 16:33:58 | **By the clock.** ETH went up, the 30-minute average left the position’s range (ticks −203350 to −202800), and `WentOut` started the 3-hour grace period. | [Out-of-range check](https://basescan.org/tx/0x592c479181c87e993cec2a34385b284d6cdc07ebce30311d8ac082065959675b) | [Cron → callback request](https://reactscan.net/tx/0xaf115a832a503929863c24e2ba77c4dab0ae023412fd87e5172767a0d78123b5) |
| 19:51:48 | **By the clock.** After the 3-hour grace period, the door-2 guard closed #6294819 in block 65685662. It paid 9.300476 USDC to the owner `0x2ab08a231389fD6c1cb368769aE5Ba3f999209e4` and returned the emptied NFT. Door 2 had no exit token and re-entry was off, so nothing was parked. The guard retired and its clock stopped. | [Automatic close](https://basescan.org/tx/0x418a96ac6fc5b05dbd8be8b3f71b718530d0dd427fcde2f92edd3b58a1d50a6c) | [Cron → callback request](https://reactscan.net/tx/0x01f821c392bf9058ebf1745d3e32a255dfaac8eec702378e6d7df81540dc2f51), then [`Retired` → clock unsubscribes and initiates return of 93.85 REACT](https://reactscan.net/tx/0xb1dde2f2d1e1eeb1cc36d3aed1dd0b24b5e583e9195d73bfba019f201e6811f5) |

On Reactscan, the clock-creation and retirement links show the originating Base event, and the Cron links show the Base callback they triggered. For rows marked **by the clock**, Reactive’s Base callback proxy `0xCc780DdE33f56f55dE778D42c930959374a4a068` called the guard on behalf of its clock. For the automatic close, the Reactive relayer `0x15C0041B27d4Cb48160A2Bd209EAB30866411ED9` sent the transaction to that proxy. No user signature was needed for the callbacks.

At 18:20 UTC the door-2 clock’s `lastCheck` was 17:40:10 UTC. It held 94.04 REACT with no debt on Reactive. The guard had 0.000194669533118226 ETH in reserve and no debt at the Base proxy. A [v2 automatic close](https://basescan.org/tx/0x418a96ac6fc5b05dbd8be8b3f71b718530d0dd427fcde2f92edd3b58a1d50a6c) is shown on chain. The daily review keeps the v1.2 exit rules (loss against holding, net pay below the owner's floor). On 27 Nov the v1.2 review [closed a position whose measured net pay had fallen below the owner's floor](https://basescan.org/tx/0x124b184d8a7d09665f5584bed8b2f230781805c3120f4eefe2f7fc18d9ad881f), swapped it into USDC and parked 9.72 USDC for the owner ([Reactive](https://reactscan.net/tx/0x96dfd58a3056af87ca27bffe48209764e73ae7f586c59ee5d4b2b721af29d2fe)); see [Full loops on mainnet (v1.2)](#full-loops-on-mainnet-v12).

## How it works

    Base                                             Reactive
    GuardFactory → PositionGuard clone
          └─ GuardCreated ──────────────────────────→ TimerHub
                                                        └─ deploys GuardTimer clone
                                                                ↑
                                                               Cron
    That guard ← Base callback proxy ← CheckRequested / ReviewRequested

The v2 clones use the same check, review, parking and re-entry rules as v1.2, in `PositionGuard`. The rules below describe contract behavior. The tables show which steps have run on mainnet.

1. **Entry.** `openFor` takes USDC or WETH, opens around the current price in the pool with the best measured pay after price swings, and stakes the position for AERO. `depositFor` stakes the Aero Slipstream NFT you already have. Both doors and staking are shown on v2. Selection by highest measured pay is not yet shown on chain.
2. **Hourly check.** The default check interval is one hour. The guard records price and pool pay, starts the grace period when the 30-minute average leaves the range, and resets it if price comes back. After the grace period, it closes if both the average and current price are still out of range.
3. **Daily review.** The guard compares the position plus earned AERO with holding the original coins. It closes if the loss against holding exceeds the owner’s limit (3% by default) or the pool’s pay after price swings falls below the owner’s floor. A close can wait when the current price is far from its average (`CloseDeferred`).
4. **Parking and re-entry.** With re-entry on, an automatic close swaps into USDC and parks it inside the guard for the owner. The guard re-enters after two qualifying readings at least 20 hours apart show a pool of the pair paying again. With re-entry off, the close pays the owner.

## Who can do what

- **The owner** can take back the NFT (`withdraw`), withdraw free callback reserve (`withdrawReserve`), close the position (`close`), take parked coins (`takeParked`), or change the exit limits (`setMaxLoss`, `setNetExit`). In v2, `withdraw` retires the guard and its clock stops and sends REACT back. The NFT withdrawal and reserve withdrawal are shown on v2. The other owner actions are not yet shown on chain on v2.
- **The Reactive clock** can only request a check or review. The guard’s close rules pay the owner or park the coins for the owner.
- **Anyone** can add funding with `fundChecks`. Topping up gives no rights to the position, parked coins or reserve.

## Use it

1. Open the [v2 page](https://araxis33.github.io/lp-guard/v2.html) and connect your wallet on Base. Keep ETH for gas as well as the funding you send with the door.
2. Choose **Put coins in** to enter with USDC or WETH. Choose **Protect a position you already have** to deposit an existing Aero Slipstream position NFT.
3. Choose a check interval of 1, 2 or 4 hours. Set the Base check reserve (minimum 0.0001 ETH), the ETH to swap for REACT (the factory requires at least 5 REACT bought), and the bridge fee budget.
4. Sign the token or NFT approval for the predicted guard. Approvals are separate zero-value transactions. Once they confirm, the page fetches the KyberSwap quote for the final transaction. Sign `openFor` or `depositFor` promptly. On 3 Dec the first `openFor` reverted with `QuoteExpired` because the quote was fetched before the approval.
5. In **Your guards**, use **Withdraw** to get the NFT back and retire the guard, **Withdraw reserve** to get the free ETH back, or **Top up checks** to add funding.

## Deploy your own copy

Use Bash (Git Bash on Windows) and Foundry. Initialize the submodules with `git submodule update --init --recursive`. Put `LIVE_PRIVATE_KEY` and `LIVE_ADDRESS` for the same deploy-only wallet in `.env.live`. The wallet needs ETH on Base and REACT on Reactive.

Run `script/live-v2.sh deploy` to deploy and `script/live-v2.sh status` to read the deployment.

1. The script checks both balances and caps the hub seed before sending anything. It deploys `PoolMath`, `GuardMeter`, `GuardExt`, `GuardCompound` and the `PositionGuard` implementation on Base.
2. It predicts the Reactive hub address from the signer’s Reactive nonce and the timer implementation address from the hub.
3. On Base it deploys `GuardFactory` with that hub and the timer implementation’s clone code hash. On Reactive it deploys `TimerHub` for that factory with exactly the predicted nonce.
4. It checks the hub address, the timer code hash on both chains and the predicted timer address for a sample guard.
5. The script signs each deployment and saves its hash before broadcast. A rerun waits for that exact transaction. `REHEARSE=1` runs only on local Anvil forks. A completed rehearsal is not yet shown in the evidence here.

## Tests

```shell
BASE_RPC_URL=https://base-rpc.publicnode.com forge test --threads 1
```

The existing suites cover the guard, the v1.2 clock, the compounding module and live-contract exits on forks. The v2 suites add `test/v2/Factory.fork.t.sol` (24 tests) and `test/v2/Timer.t.sol` (18 tests).

The Base fork suites pin block 56,197,000. Use `FORK_BLOCK=<n>` to select another block. The tests use real Aero pools and gauges for entry, price and pay readings, checks, reviews, moves, parking, re-entry and compounding. With a rate-limited public RPC, use `--threads 1` or rerun failed tests with `--rerun`.

`test/LiveExit.fork.t.sol` checks v1.2 owner exits on forks of Base and Reactive. It takes the parked coins back, checks that a stranger cannot take them and that they can only be taken once, and checks that the deployer can stop the clock and recover REACT. It uses `BASE_RPC` and `REACT_RPC`. Use `LIVE_BLOCK` and `REACT_BLOCK` to pin the forks, with a Base block where the coins were still parked for the parked-coins test. No mainnet transactions are sent.

## Known limits

- Not audited. Use small amounts.
- The KyberSwap quote expires within about a minute. The page fetches it after approvals confirm. Sign the final transaction promptly.
- Budget about 0.000006 ETH per check, or about 16 checks from 0.0001 ETH. The first door-1 check paid the Base proxy 0.000006 ETH. The door-2 reserve went from 0.0002 ETH to 0.000194669533118226 ETH after its first checks. Add reserve with **Top up checks**.
- The bridge fee budget sent with either door is not returned.
- An NFT sent directly to a guard with plain `transferFrom` has no owner on record. Use **Protect a position you already have**.
- The exit swap into USDC can fail (`ExitSwapFailed`). The guard then parks both coins as they are. This failure path is not yet shown on chain.
- A quiet pool is measured slowly because the readings need swaps.
- Re-entry needs two daily readings in a row above the floor, at least 20 hours apart. A reading below the floor resets the count.

## Earlier versions (still on chain)

### v1.2

v1.2 went live on 26 Nov 2026. All five contracts are exact matches on Sourcify from commit `016d379`.

| Contract | Chain | Address | Sourcify |
|---|---|---|---|
| `PositionGuard` | Base 8453 | `0x6D8515f34F020b5D274B5B08b2322Ae41E0b5E85` | [Exact match](https://repo.sourcify.dev/8453/0x6D8515f34F020b5D274B5B08b2322Ae41E0b5E85) |
| `GuardExt` (owner functions through the guard’s fallback) | Base 8453 | `0xc3947bD337ba350fB6393b83BA8dF3d3fC57ef39` | [Exact match](https://repo.sourcify.dev/8453/0xc3947bD337ba350fB6393b83BA8dF3d3fC57ef39) |
| `GuardMeter` (pool pay and price snapshots) | Base 8453 | `0xDe2F195DfBe40b903a72a6e791515079b27d93ea` | [Exact match](https://repo.sourcify.dev/8453/0xDe2F195DfBe40b903a72a6e791515079b27d93ea) |
| `PoolMath` | Base 8453 | `0x692e061A6Cc574cEf3b64bAed4F0f4F1D335d03b` | [Exact match](https://repo.sourcify.dev/8453/0x692e061A6Cc574cEf3b64bAed4F0f4F1D335d03b) |
| `GuardReactive` (clock) | Reactive 1597 | `0xAC3987961BD8e05b707D984023014Af6F4260bac` | [Exact match](https://repo.sourcify.dev/1597/0xAC3987961BD8e05b707D984023014Af6F4260bac) |

#### Full loops on mainnet (v1.2)

Position #5069066, WETH/USDC on Aero. The owner put in 0.00608 WETH with `open`, and the guard swapped half into USDC. The clock sent the callbacks. The owner signed the funded entry and final withdrawal on Base.

| # | What happened | Reactive (1597) | Base (8453) |
|---|---|---|---|
| 0 | 26 Nov 14:37 UTC: 0.00608 WETH in, the guard swaps half into USDC, opens and stakes the position | — | `Deposited` [0xfc31734a…3bceb](https://basescan.org/tx/0xfc31734ac30385a31c1acde708687eab573028f0da21d371e04da2400ed3bceb) |
| 1 | 26 Nov 21:49 UTC: first daily review. Hold $9.8948, position $9.8939, AERO $0.0116, stays open | — | `Reviewed` [0x2743f90a…04dd9](https://basescan.org/tx/0x2743f90a53375cc801c37d369c3f72b96d477673b76a1b69ad5ace343e904dd9) |
| 2 | 27 Nov 15:19 UTC: hourly check, 30-min average price left the range (tick −202221), grace clock starts | `CheckRequested` [0x81d47399…cb087](https://reactscan.net/tx/0x81d47399c55322a08ae5522f3f3389e6e61815779040df2b5ea77a40780cb087) | `WentOut` [0xd133a4e1…3a5a0](https://basescan.org/tx/0xd133a4e1894dc9b38ec5f315bc68c4efb152538a00bdb56e8cfd5dbc1a23a5a0) |
| 3 | 27 Nov 16:25 UTC: hourly check, average price back in range (tick −202114) before the grace period ran out, clock reset | `CheckRequested` [0x8f715ed5…98d85](https://reactscan.net/tx/0x8f715ed5db46455abbcb14eb5e237a53574ea501306dfe170a0afd81e0098d85) | `CameBack` [0x38bb1032…3b6f8](https://basescan.org/tx/0x38bb1032333844ec89fbcd4ad7e53999742b08e1e92dc5a5c198abf43d03b6f8) |
| 4 | 27 Nov 21:51 UTC: daily review. The pool paid about 1.01% a day less than its price swings cost, so the guard closed the position, swapped into USDC and parked 9.72 USDC for the owner | `ReviewRequested` [0x96dfd58a…9d2fe](https://reactscan.net/tx/0x96dfd58a3056af87ca27bffe48209764e73ae7f586c59ee5d4b2b721af29d2fe) | `NetExitDue`, `Reviewed(closed=true)`, `Closed`, `Parked` [0x124b184d…d881f](https://basescan.org/tx/0x124b184d8a7d09665f5584bed8b2f230781805c3120f4eefe2f7fc18d9ad881f) |
| 5 | 1 Dec 22:25 UTC: the clock re-entered by itself, opening and staking #6003342 in CL50 | — | `Reentered` [0x60cbe002…f7e7](https://basescan.org/tx/0x60cbe0025016d72e1df1f028983f6c436545e5e30abf5536e2cf5c924101f7e7) |
| 6 | 3 Dec 11:30 UTC: the owner took back 8.917 USDC with `takeParked` | — | [Take parked coins](https://basescan.org/tx/0x87b13b6a04bed7abf241fdeaf955448a807696ca1d711ab86d9e5d15bddbeea8) |

Reactive’s system `Cron1000` event runs about every 17 minutes. When an hour or a day has passed, `GuardReactive` emits `CheckRequested` or `ReviewRequested` and sends the callback in the same Reactive transaction. The linked Base callbacks landed about 2 seconds later. A review goes first and resets the hourly timer.

The owner got back 8.917 USDC against the 26 Nov entry of $9.88, a difference of −$0.96. About −$0.64 came from the ETH price drop and about −$0.32 was the cost of the guard’s work. The guard did what it was set to do. It closed when the pool paid less than its swings cost, parked in USDC, and re-entered when the pool paid again. At $10, gas and callbacks are a visible share.

#### Deploy v1.2

Check out `016d379` and initialize the submodules. Set `LIVE_PRIVATE_KEY`, `LIVE_ADDRESS`, `RX_VALUE=20ether` and `CB_VALUE=0.0005ether` in `.env.live`. Run `script/live.sh deploy` and `script/live.sh status`. The script deploys the clock on Reactive, then the libraries and guard on Base. `script/live.sh stop` stops the clock and `script/live.sh withdraw 5ether` takes 5 REACT back. Both funding variables must be set for every command.

`BASE_RPC` and `REACT_RPC` override the public RPCs. The script resumes from `STATE` (default `.live-state`). Use a fresh state file for a fresh deployment. If a deployment lands before the script saves the address, record it under the corresponding key (`RX`, `PM`, `MT`, `EX` or `PG`) before rerunning. To use your deployment from the page, set `CFG.guard` in `web/index.html` to your guard and serve `web/` with `python -m http.server 8000 --directory web`.

### Retired v1.1 and v1.0

- v1.1 `PositionGuard` on **Base 8453**, `0x426B54428325Cc674a7f97D435CB0Dff160C01Dd`, has no positions left. The same address is the v2 `TimerHub` on **Reactive 1597**, from the same deployer nonce on the two chains. The v1.1 guard closed a position by itself after 3.5 hours out of range and sent the coins and AERO to the owner. [WentOut](https://basescan.org/tx/0x53c85daca1712ef873dea072b92a69d03a32070fe97ae6e3504cd6a15361b192), [Closed](https://basescan.org/tx/0x2c9e109bce994c487da982138acdd593f079fe258b5dc0e8f2f9159ef641e97b).
- v1.0 `PositionGuard` on Base 8453 was `0x249f0A7145Fa806F64DdeE142b7F8453152b2f15`. Its `GuardReactive` on Reactive 1597 was `0x339c03A3De7d128C2b04ee54A90f5bD285fBc7e8`.

### Testnet proof (12 Nov 2026)

The first round trip ran on Ethereum Sepolia and Reactive Lasna. The position closed 96 seconds after the price left the range, with a 60-second grace period, for 0.062 lREACT. `GuardReactive` on Lasna was `0x4c4c214e0F5Cce22bcC8845943813A6f5BFA7A78`. `ProbeGuard` on Sepolia was `0x89e1475F89130288d34e9233EcFc4b5f82970F06`. The triggering swap was `0xb2528f6edaac91170407c87d6f7004a448ef96731bc11139c9451b8edde7822a`. To repeat, run `script/probe.sh fund 0.03ether`, `script/probe.sh deploy` and `script/probe.sh run`.

## License

MIT
