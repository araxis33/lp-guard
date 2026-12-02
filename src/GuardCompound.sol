// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {GuardCore} from "./GuardCore.sol";
import {MulDiv} from "./lib/MulDiv.sol";
import {ICLPool, ICLGauge, ICLGaugeFactory, IERC20, INonfungiblePositionManager} from "./interfaces/IAero.sol";

/// @dev v2: what a guard reads from the GuardFactory that made it.
interface IFactoryV2 {
    function REACT() external view returns (address);
    function BRIDGE() external view returns (address);
}

/// @dev Reactive Bridge on Base: REACT ERC20 in, native REACT to `recipient` on Reactive Network. Excess ETH and a
///      message that could not be delivered both come back to the sender (this guard).
interface IReactBridgeV2 {
    function bridge(uint256 uniqueish, address recipient, uint256 amount) external payable;
}

/// @title GuardCompound
/// @notice v1.3: puts a staked position's AERO back into the same position (same NFT, same range) instead
///         of paying it out. Runs only through PositionGuard's `fallback` (delegatecall), on the guard's
///         storage and balances, like GuardExt.
///
///         One compound, inside the hourly check: unstake (the gauge pays the AERO to the guard), swap the
///         AERO into the position's two tokens in the shares its range holds them now, add them to the
///         position's liquidity, stake it again. What the range does not take goes to the owner. It all
///         runs in one call that the check wraps in `try`: if any step fails, nothing happened.
///
///         Accounting: the hold baseline (entry0/entry1) stays the one the position started with, and the
///         compounded AERO shows up as position value; `aeroPaid` only counts AERO actually sent out. So
///         "position + AERO paid against simply holding" stays honest.
contract GuardCompound is GuardCore {
    using MulDiv for uint256;

    /// @notice Least value of the AERO that must come out of the swaps, in the pool's token1 at the
    ///         30-minute average (each swap alone is held to 98%; this caps a two-swap route too).
    uint256 public constant MIN_OUT_PCT = 97;

    /// @dev This contract's own address: a call straight to it (not through the guard) is refused.
    address private immutable self;

    constructor(address npm_, address aero_, address callbackProxy_, address reactive_, address sugar_, address meter_)
        GuardCore(npm_, aero_, callbackProxy_, reactive_, sugar_, meter_)
    {
        self = address(this);
    }

    /// @notice Turn compounding on (`minAero` = least AERO worth one compound) or off (0). Owner only, staked
    ///         positions only; a pair without AERO needs its price pool set first (the AERO is sold there).
    ///         Off again, the daily review pays AERO out as before. Moving the position or going back in
    ///         makes a new NFT: the setting follows it there (v2; it waits COMPOUND_GAP again).
    function setCompound(uint256 tokenId, uint96 minAero) external {
        if (address(this) == self) revert NotGuarded();
        Guarded storage g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        if (minAero > 0) {
            if (g.gauge == address(0)) revert BadLimit();
            (address t0, address t1) = _poolTokens(g.pool);
            if (t0 != address(aero) && t1 != address(aero) && _pricePool[tokenId] == address(0)) revert BadPricePool();
        }
        _compound[tokenId] = Compound({owner: msg.sender, min: minAero});
        _compoundAt[tokenId] = uint64(block.timestamp);
        emit CompoundSet(tokenId, minAero);
    }

    // ---- v2: one guard per position (a clone made by GuardFactory) ----

    /// @notice Set up a fresh clone once: who it serves and its clock on Reactive. Called by GuardFactory in the
    ///         same transaction that made the clone; the caller is recorded as the factory.
    function initialize(address user_, address timer_) external {
        if (address(this) == self || factory != address(0) || user_ == address(0) || timer_ == address(0)) {
            revert NotGuarded();
        }
        factory = msg.sender;
        user = user_;
        timer = timer_;
    }

    /// @notice Close for good when the price leaves [below, above] (ticks of the pair, token1 per token0; use
    ///         the int24 bounds to leave one side open), seen at two checks at least 30 minutes apart. Owner only.
    function setPriceExit(int24 below, int24 above, bool on) external {
        if (address(this) == self) revert NotGuarded();
        if (msg.sender != user || user == address(0)) revert NotOwner();
        if (on && below >= above) revert BadLimit();
        _px = PriceExit({below: below, above: above, on: on, seenAt: 0, seenAbove: false});
        emit PriceExitSet(below, above, on);
    }

    function priceExit() external view returns (int24 below, int24 above, bool on, uint64 seenAt) {
        PriceExit memory x = _px;
        return (x.below, x.above, x.on, x.seenAt);
    }

    /// @notice The ETH this guard holds pays its own callbacks on Base. The owner takes any of it back at any
    ///         time, after what the callback proxy is owed is settled (see `freeReserve`).
    function withdrawReserve(uint256 amount) external lock {
        if (address(this) == self) revert NotGuarded();
        if (msg.sender != user || user == address(0)) revert NotOwner();
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        _coverDebt();
        // type(uint256).max takes everything that is free; any other amount is exact (reverts if not free)
        if (amount == type(uint256).max) amount = address(this).balance;
        _pay(payable(msg.sender), amount);
        emit ReserveWithdrawn(amount, debt);
    }

    /// @notice v2: the owner took `amount` ETH of the reserve back, after `debtPaid` went to the callback proxy.
    event ReserveWithdrawn(uint256 amount, uint256 debtPaid);

    /// @notice The compounding setting of a position and when it last compounded (or was turned on).
    function compoundOf(uint256 tokenId) external view returns (address owner, uint96 minAero, uint64 at) {
        Compound memory c = _compound[tokenId];
        return (c.owner, c.min, _compoundAt[tokenId]);
    }

    /// @dev Called by the guard on itself from the hourly check, under its lock. Returns without doing
    ///      anything when a compound is not due or not safe right now; reverts (and so undoes everything)
    ///      when one that started cannot finish within its limits.
    function compoundStep(uint256 tokenId) external {
        if (msg.sender != address(this)) revert NotOwner();
        Guarded memory g = _guarded[tokenId];
        Compound memory c = _compound[tokenId];
        if (g.gauge == address(0) || c.min == 0 || c.owner != g.owner) return;
        if (block.timestamp < _compoundAt[tokenId] + COMPOUND_GAP) return;
        address via = _pricePool[tokenId];
        (,, address t0, address t1,, int24 lower, int24 upper,,,,,) = npm.positions(tokenId);
        // a pair without AERO whose price pool was cleared cannot sell the AERO: not a failure to retry hourly
        if (t0 != address(aero) && t1 != address(aero) && via == address(0)) return;
        ICLGauge gauge = ICLGauge(g.gauge);
        // deferred AERO belongs to the guard's account, not to a position: leave it alone (Codex 28.11)
        if (gauge.deferredEmissions(address(this)) != 0) return;
        // rewards claimed within minStakeBlocks of the last deposit are forfeited (100% on Base, 28.11)
        (uint256 minBlocks,) = ICLGaugeFactory(gauge.gaugeFactory()).effectivePenaltyConfig(address(gauge));
        if (block.number < gauge.depositBlock(tokenId) + minBlocks) return;
        {
            uint256[] memory ids = new uint256[](1);
            ids[0] = tokenId;
            if (gauge.earned(address(this), ids) < c.min) return;
        }
        // only in range: out of range the position takes one token and earns nothing anyway
        if (!_inRange(g.pool, lower, upper)) return;

        // everything below is measured against these, so coins parked for others are never touched
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));
        uint256 bA = aero.balanceOf(address(this));

        // unstake: the gauge claims this position's AERO (and any fees of the NFT) to the guard
        nftExpected = 1;
        gauge.withdraw(tokenId);
        nftExpected = 0;
        if (gauge.deferredEmissions(address(this)) != 0) revert TransferFailed(); // AERO not paid: undo
        uint256 got = aero.balanceOf(address(this)) - bA;
        if (got < c.min) revert TooLittleReceived();

        uint256 px = meter.aeroPrice(g.pool, via); // 1e18 AERO in token1, 30-minute averages
        uint256 aeroValue = got.mulDiv(px, 1e18);
        _toPair(g.pool, via, t0, t1, got, lower, upper);
        // the swaps may have pushed the price across an edge: adding then would restake out of range (Codex 28.11)
        if (!_inRange(g.pool, lower, upper)) revert TooLittleReceived();

        uint160 sp = sugar.getSqrtRatioAtTick(_twapTick(g.pool));
        uint256 a0 = IERC20(t0).balanceOf(address(this)) - b0;
        uint256 a1 = IERC20(t1).balanceOf(address(this)) - b1;
        uint256 have = _in1(a0, sp) + a1;
        if (have * 100 < aeroValue * MIN_OUT_PCT) revert TooLittleReceived();

        IERC20(t0).approve(address(npm), a0);
        IERC20(t1).approve(address(npm), a1);
        (, uint256 used0, uint256 used1) = npm.increaseLiquidity(
            INonfungiblePositionManager.IncreaseLiquidityParams({
                tokenId: tokenId,
                amount0Desired: a0,
                amount1Desired: a1,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp
            })
        );
        // most of it must go in; a range that took little waits for a better hour (Codex 28.11)
        if ((_in1(used0, sp) + used1) * 10 < have * 9) revert TooLittleReceived();

        npm.approve(address(gauge), tokenId);
        gauge.deposit(tokenId);

        // never below where this started: coins parked for others stay whole (Codex 28.11)
        if (IERC20(t0).balanceOf(address(this)) < b0 || IERC20(t1).balanceOf(address(this)) < b1) {
            revert TransferFailed();
        }
        // what the range did not take, and anything the gauge sent along, goes to the owner; leftover AERO
        // (as a pair token or not) is AERO paid out, so the standing keeps counting it (Codex 28.11)
        uint256 leftA = aero.balanceOf(address(this)) - bA;
        // the other leftovers came from AERO too: counted back in AERO at the same price (Codex 28.11, round 3)
        uint256 l0 = t0 == address(aero) ? 0 : IERC20(t0).balanceOf(address(this)) - b0;
        uint256 l1 = t1 == address(aero) ? 0 : IERC20(t1).balanceOf(address(this)) - b1;
        _guarded[tokenId].aeroPaid += leftA + (_in1(l0, sp) + l1).mulDiv(1e18, px);
        _sendNew(t0, g.owner, b0);
        _sendNew(t1, g.owner, b1);
        if (address(aero) != t0 && address(aero) != t1 && leftA > 0 && !aero.transfer(g.owner, leftA)) {
            revert TransferFailed();
        }
        _compoundAt[tokenId] = uint64(block.timestamp);
        emit Compounded(tokenId, got, used0, used1);
    }

    /// @dev Both the 30-minute average and the current price inside [lower, upper), and the pool not pushed.
    function _inRange(address pool, int24 lower, int24 upper) internal view returns (bool) {
        int24 avg = _twapTick(pool);
        (, int24 spot,,,,) = ICLPool(pool).slot0();
        int24 gap = spot > avg ? spot - avg : avg - spot;
        return avg >= lower && avg < upper && spot >= lower && spot < upper && gap <= MAX_SPOT_DEVIATION;
    }

    /// @dev Turns `amount` AERO into the two tokens of `pool` in the value shares its range [lower, upper)
    ///      holds them at the 30-minute average. AERO in the pair: one swap in the pool itself. Otherwise:
    ///      all AERO into the price pool's other token (one of the pair), then that token's share across.
    function _toPair(address pool, address via, address t0, address t1, uint256 amount, int24 lower, int24 upper)
        internal
    {
        address coin = address(aero); // the token we hold now
        if (t0 != coin && t1 != coin) {
            address x = ICLPool(via).token0() == coin ? ICLPool(via).token1() : ICLPool(via).token0();
            uint256 bx = IERC20(x).balanceOf(address(this));
            _leg(via, coin, amount);
            amount = IERC20(x).balanceOf(address(this)) - bx;
            coin = x;
        }
        // value share of token0 in the range at the average price, 1e18 = all
        uint256 share0 = _share0(pool, lower, upper);
        uint256 across = coin == t0 ? amount.mulDiv(1e18 - share0, 1e18) : amount.mulDiv(share0, 1e18);
        if (across > 0) _leg(pool, coin, across);
    }

    /// @dev Value share of token0 (1e18 = all) of liquidity in [lower, upper) at the pool's 30-minute average.
    function _share0(address pool, int24 lower, int24 upper) internal view returns (uint256) {
        uint160 sp = sugar.getSqrtRatioAtTick(_twapTick(pool));
        uint160 sl = sugar.getSqrtRatioAtTick(lower);
        uint160 su = sugar.getSqrtRatioAtTick(upper);
        // per unit of liquidity: amount0 = (su - sp) / (sp * su) * Q96, amount1 = (sp - sl) / Q96
        uint256 amt0 = uint256(su - sp).mulDiv(Q96, sp).mulDiv(Q96, su);
        uint256 amt1 = uint256(sp - sl);
        uint256 v0 = _in1(amt0, sp);
        return v0.mulDiv(1e18, v0 + amt1);
    }

    /// @dev Swaps all `amountIn` of `tokenIn` in `pool` (a pool of the factory) for its other token, valued at
    ///      the 30-minute average: at least 98% of that value, never past MAX_SPOT_DEVIATION from it, and the
    ///      whole input must be sold (a price limit could otherwise stop it half way).
    function _leg(address pool, address tokenIn, uint256 amountIn) internal {
        (address p0, address p1) = _poolTokens(pool);
        bool zeroForOne = tokenIn == p0;
        if (!zeroForOne && tokenIn != p1) revert BadSwapPool();
        int24 avg = _twapTick(pool);
        uint160 sp = sugar.getSqrtRatioAtTick(avg);
        uint256 fair = zeroForOne ? _in1(amountIn, sp) : amountIn.mulDiv(Q96, sp).mulDiv(Q96, sp);
        uint256 before = IERC20(tokenIn).balanceOf(address(this));
        _swap(
            pool,
            zeroForOne,
            tokenIn,
            zeroForOne ? p1 : p0,
            amountIn,
            fair * 98 / 100,
            sugar.getSqrtRatioAtTick(zeroForOne ? avg - MAX_SPOT_DEVIATION : avg + MAX_SPOT_DEVIATION)
        );
        if (before - IERC20(tokenIn).balanceOf(address(this)) < amountIn) revert TooLittleReceived();
    }

    // ---- views moved here from PositionGuard in v1.3 (it no longer fits 24 KB with compounding) ----

    /// @notice AERO the position has earned in the gauge and not yet claimed.
    function pendingAero(uint256 tokenId) external view returns (uint256) {
        Guarded memory g = _guarded[tokenId];
        if (g.gauge == address(0)) return 0;
        uint256[] memory ids = new uint256[](1);
        ids[0] = tokenId;
        return ICLGauge(g.gauge).earned(address(this), ids);
    }

    /// @notice The review's numbers for a position right now, without acting on them. All in the pool's
    ///         token1 at the 30-minute average price. With compounding on, `aeroValue` includes the AERO
    ///         held back in the gauge for the next compound.
    function standing(uint256 tokenId)
        external
        view
        returns (uint256 holdValue, uint256 positionValue, uint256 aeroValue)
    {
        return _standing(tokenId);
    }

    /// @notice The other pools this position may be moved into.
    function alternatesOf(uint256 tokenId) external view returns (address[] memory) {
        return alternates[tokenId];
    }

    /// @notice `netRate` for this position's own pool and range, per day (1e18 = 100% of its value),
    ///         and whether all of it was measured (see PositionGuard's review).
    function netPerDay(uint256 tokenId) external view returns (int256 net, bool measured) {
        return _netPerDay(tokenId);
    }

    /// @notice Positions the daily review goes through.
    function reviewCount() external view returns (uint256) {
        return _reviewList.length;
    }

    function guarded(uint256 id) external view returns (Guarded memory) {
        return _guarded[id];
    }

    function parked(uint256 id) external view returns (Park memory) {
        return _parked[id];
    }

    function parkedTotal(address token) external view returns (uint256) {
        return _parkedTotal[token];
    }

    function reviewList(uint256 i) external view returns (uint256) {
        return _reviewList[i];
    }

    function pricePool(uint256 id) external view returns (address) {
        return _pricePool[id];
    }

    function rangeWatch(uint256 id) external view returns (RangeWatch memory) {
        return _rangeWatch[id];
    }

    function moveVote(uint256 id) external view returns (address) {
        return _moveVote[id];
    }

    function netExitBps(uint256 id) external view returns (uint16) {
        return _netExitBps[id];
    }

    function reenterOn(uint256 id) external view returns (bool) {
        return _reenterOn[id];
    }

    function exitToken(uint256 id) external view returns (address) {
        return _exitToken[id];
    }

    // ---- owner settings and v2 REACT/reserve functions (moved here from GuardExt in v2: size) ----

    /// @notice Keep (true) or send out (false) the coins when the guard closes this position by itself.
    function setReenter(uint256 tokenId, bool on) external {
        Guarded storage g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        if (on && g.gauge == address(0)) revert BadLimit();
        if (on && _pricePool[tokenId] == address(0)) {
            (address t0, address t1) = _poolTokens(g.pool);
            if (t0 != address(aero) && t1 != address(aero)) revert BadPricePool();
        }
        _reenterOn[tokenId] = on;
    }

    /// @notice Take parked coins back, at any moment. Needs nothing but the two transfers.
    function takeParked(uint256 id) external lock {
        Park memory k = _parked[id];
        if (k.owner != msg.sender) revert NotOwner();
        _unpark(id, k);
        _forget(id);
        if (k.bal0 > 0 && !IERC20(k.token0).transfer(k.owner, k.bal0)) revert TransferFailed();
        if (k.bal1 > 0 && !IERC20(k.token1).transfer(k.owner, k.bal1)) revert TransferFailed();
        emit Unparked(id, k.owner, k.bal0, k.bal1);
        _maybeRetire();
    }

    /// @notice Take the position back as it is, with any AERO it earned.
    function withdraw(uint256 tokenId) external lock {
        Guarded memory g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        delete _guarded[tokenId];
        _forget(tokenId);
        _unstake(tokenId, g, g.owner);
        npm.transferFrom(address(this), g.owner, tokenId);
        emit Withdrawn(tokenId, g.owner);
        _maybeRetire();
    }

    /// @notice Set how far behind simply holding the position may fall before the daily review
    ///         closes it, in basis points (100 = 1%). Zero: the review only reports, never closes.
    function setMaxLoss(uint256 tokenId, uint16 maxLossBps) external {
        Guarded storage g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        if (maxLossBps >= 10_000) revert BadLimit();
        g.maxLossBps = maxLossBps;
        emit MaxLossSet(tokenId, maxLossBps);
    }

    /// @notice Name up to three other pools of the same two tokens (for example the same pair with a
    ///         different price step) that this position may be moved into when they pay more.
    ///         An empty list turns moving off.
    function setAlternates(uint256 tokenId, address[] calldata pools) external {
        Guarded storage g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        if (pools.length > MAX_ALTERNATES) revert TooManyAlternates();
        (address t0, address t1) = _poolTokens(g.pool);
        for (uint256 i = 0; i < pools.length; i++) {
            (address a0, address a1) = _poolTokens(pools[i]);
            if (a0 != t0 || a1 != t1 || pools[i] == g.pool) revert NotSamePair();
        }
        if (pools.length != 0) _needsAeroPrice(tokenId, g.pool);
        alternates[tokenId] = pools;
        emit AlternatesSet(tokenId, pools);
    }

    /// @notice Name the pool that prices AERO for this position when its own pool has no AERO in it:
    ///         a pool of AERO and one of the position's two tokens (for WETH/USDC, AERO/WETH or
    ///         AERO/USDC). Owner only, so nobody can point the guard at a thin pool whose price is
    ///         cheap to move. Zero turns it off.
    function setPricePool(uint256 tokenId, address via) external {
        Guarded storage g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        if (via != address(0)) {
            meter.aeroPrice(g.pool, via); // reverts unless it prices AERO for this pool
        } else {
            (address t0, address t1) = _poolTokens(g.pool);
            if (t0 != address(aero) && t1 != address(aero)) {
                // parked coins go back in on AERO pay: a pair without AERO must keep its price (Codex 26.11)
                if (_reenterOn[tokenId]) revert BadPricePool();
                // v2: net exit and moves are measured on that price too (Codex v2 r3)
                if (user != address(0) && (_netExitBps[tokenId] != 0 || alternates[tokenId].length != 0)) {
                    revert BadPricePool();
                }
                // without a price the AERO cannot be sold: compounding stops, the review pays out again (round 3)
                delete _compound[tokenId];
            }
        }
        _pricePool[tokenId] = via;
        emit PricePoolSet(tokenId, via);
    }

    /// @notice Close at the review when sitting in the pool no longer pays: the AERO the pool pays
    ///         (priced in token1) minus what the position is expected to lose to price swings
    ///         (`netRate`) is below minus `bpsPerDay` basis points of its value a day. Owner only.
    ///         Zero turns it off. Only staked positions earn AERO, so it only acts on those, and only
    ///         once the pool's pay, price swings and AERO price have all been measured.
    function setNetExit(uint256 tokenId, uint16 bpsPerDay) external {
        Guarded storage g = _guarded[tokenId];
        if (g.owner != msg.sender) revert NotOwner();
        if (bpsPerDay >= 10_000) revert BadLimit();
        if (bpsPerDay != 0) _needsAeroPrice(tokenId, g.pool);
        _netExitBps[tokenId] = bpsPerDay;
        emit NetExitSet(tokenId, bpsPerDay);
    }

    /// @notice Sends `amount` of the REACT this guard holds to its clock on Reactive Network, with msg.value as the
    ///         bridge fee (the bridge returns any excess here, to the reserve). The factory does it right after buying
    ///         the REACT; the owner does it to resend REACT that a failed delivery brought back here.
    function sendToClock(uint256 amount) external payable lock {
        if (address(this) == self) revert NotGuarded();
        if (user == address(0) || (msg.sender != factory && msg.sender != user)) revert NotOwner();
        if (retired) revert Retired_();
        IFactoryV2 f = IFactoryV2(factory);
        address r = f.REACT();
        address b = f.BRIDGE();
        if (amount == 0 || IERC20(r).balanceOf(address(this)) < amount + _parkedTotal[r]) revert TooLittleReceived();
        IERC20(r).approve(b, amount);
        uint256 before = address(this).balance - msg.value;
        // a fresh id per message: the Reactive side keys deliveries on (id, amount, sender, recipient)
        IReactBridgeV2(b).bridge{value: msg.value}(
            uint256(keccak256(abi.encode(address(this), ++_bridgeNonce))), timer, amount
        );
        // the bridge returns what its fee did not need: back to whoever paid it, not into the billable reserve;
        // a payer that refuses ETH leaves it here, in the reserve the owner takes back any time
        uint256 extra = address(this).balance - before;
        if (extra != 0) {
            (bool ok,) = payable(msg.sender).call{value: extra, gas: 50_000}("");
            if (!ok) emit FeeKept(extra);
        }
    }

    /// @notice The bridge-fee surplus could not be paid back to its payer and stayed in the reserve.
    event FeeKept(uint256 amount);

    /// @notice The owner takes REACT on this guard (for example brought back by a failed delivery) to their wallet.
    function takeReact() external lock {
        if (address(this) == self) revert NotGuarded();
        if (user == address(0) || msg.sender != user) revert NotOwner();
        address r = IFactoryV2(factory).REACT();
        uint256 free = IERC20(r).balanceOf(address(this)) - _parkedTotal[r];
        if (free > 0 && !IERC20(r).transfer(user, free)) revert TransferFailed();
    }

    /// @notice Anyone may settle what the callback proxy is owed from this guard's own ETH, so callbacks resume.
    function coverDebt() external {
        if (address(this) == self) revert NotGuarded();
        _coverDebt();
    }

    /// @notice ETH the owner can take back now: the reserve minus what the callback proxy is owed.
    function freeReserve() external view returns (uint256) {
        uint256 d = _SERVICE_PROVIDER.debt(address(this));
        return address(this).balance > d ? address(this).balance - d : 0;
    }

    /// @dev Pools are compared, and the net rule measured, on AERO pay priced in token1: a pair without AERO
    ///      needs its price pool first, or the setting could never act (Codex v2 r2).
    function _needsAeroPrice(uint256 tokenId, address pool) internal view {
        if (user == address(0)) return; // v1 (live) keeps its behaviour
        (address t0, address t1) = _poolTokens(pool);
        if (t0 != address(aero) && t1 != address(aero) && _pricePool[tokenId] == address(0)) revert BadPricePool();
    }
}
