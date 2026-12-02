// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {GuardCore} from "./GuardCore.sol";
import {ICLPool, ICLGauge, IERC20, INonfungiblePositionManager} from "./interfaces/IAero.sol";

/// @dev The guard's own getter of its second module (GuardExt hands on what it does not have).
interface IExt2Of {
    function ext2() external view returns (address);
}

/// @title GuardExt
/// @notice The owner functions and views of PositionGuard. Only meant to run through the guard's
///         `fallback` (delegatecall), on the guard's storage and balances; called directly it works on its
///         own empty storage and holds nothing.
contract GuardExt is GuardCore {
    /// @dev This contract's own address: a call straight to it (not through the guard) is refused, so
    ///      nothing can be minted to an address that has no way to give it back (Codex 26.11).
    address private immutable self;

    constructor(address npm_, address aero_, address callbackProxy_, address reactive_, address sugar_, address meter_)
        GuardCore(npm_, aero_, callbackProxy_, reactive_, sugar_, meter_)
    {
        self = address(this);
    }

    // ---- owner functions (moved here from PositionGuard in v2: it no longer fits 24 KB) ----

    /// @notice Hand a position to the guard. The caller must own it and have approved the guard.
    ///         The review compares against what the position holds at this moment.
    /// @param stake true to stake it in the pool's gauge (earns AERO), false to hold it unstaked (earns fees).
    /// @param graceSeconds how long the price must stay outside the position's range before it is
    ///        closed automatically. Zero turns the automatic close off.
    /// @dev Any ETH sent along stays in the guard and pays for the Reactive callback.
    function deposit(uint256 tokenId, bool stake, uint32 graceSeconds) external payable lock {
        if (_parked[tokenId].owner != address(0)) revert IsParked();
        _slotFree();
        address who = _caller();
        npm.transferFrom(who, address(this), tokenId);
        // fees the NFT earned before go to the owner, not stuck here when the gauge collects them (Codex 28.11)
        npm.collect(
            INonfungiblePositionManager.CollectParams({
                tokenId: tokenId, recipient: who, amount0Max: type(uint128).max, amount1Max: type(uint128).max
            })
        );
        // a compounding setting left from an earlier stay of this NFT does not come back with it
        delete _compound[tokenId];
        (uint160 sqrtP,,,,,) = ICLPool(_poolOf(tokenId)).slot0();
        (uint256 a0, uint256 a1) = sugar.principal(address(npm), tokenId, sqrtP);
        _record(tokenId, 0, a0, a1);
        _guard(tokenId, who, stake, graceSeconds);
    }

    /// @notice Everything GuardExt does not have runs in the guard's second module (`ext2`), on the guard's state.
    fallback() external payable {
        if (address(this) == self) revert NotGuarded();
        address e = IExt2Of(address(this)).ext2();
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, 0, calldatasize())
            let ok := delegatecall(gas(), e, ptr, calldatasize(), 0, 0)
            returndatacopy(ptr, 0, returndatasize())
            switch ok
            case 0 { revert(ptr, returndatasize()) }
            default { return(ptr, returndatasize()) }
        }
    }

    /// @notice One step in: take the tokens (either amount may be zero), pick the pool of the pair that
    ///         has earned the most net of price swings among `p.pool` and `p.alternates` (`p.pool` while
    ///         none is measured), swap part of the bigger side in that pool so both sides match, open a
    ///         position around the current price, stake it and guard it for the caller. The other pools
    ///         become its alternates. Whatever the pool did not take goes straight back to the caller.
    /// @dev Any ETH sent along stays in the guard and pays for the Reactive callback.
    function open(OpenParams calldata p) external payable lock returns (uint256 tokenId) {
        if (address(this) == self) revert NotGuarded();
        _slotFree();
        if (p.halfWidth == 0) revert BadWidth();
        if (p.maxLossBps >= 10_000) revert BadLimit();
        if (p.alternates.length > MAX_ALTERNATES) revert TooManyAlternates();
        (address t0, address t1) = _poolTokens(p.pool);
        // coins already on the guard (parked for others) are never part of this entry
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));
        _pull(t0, p.amount0);
        _pull(t1, p.amount1);
        int24 half = int24(uint24(p.halfWidth)) * ICLPool(p.pool).tickSpacing();
        address[] memory all = new address[](p.alternates.length + 1);
        all[0] = p.pool;
        for (uint256 i = 0; i < p.alternates.length; i++) {
            (address a0, address a1) = _poolTokens(p.alternates[i]);
            if (a0 != t0 || a1 != t1 || p.alternates[i] == p.pool) revert NotSamePair();
            all[i + 1] = p.alternates[i];
        }
        // pools are compared on AERO pay priced in token1: without a price for AERO the ranking means nothing
        if (p.pricePool != address(0)) meter.aeroPrice(p.pool, p.pricePool);
        else if ((all.length > 1 || p.reenter) && t0 != address(aero) && t1 != address(aero)) revert BadPricePool();
        // going back in is judged on AERO pay, which only a staked position earns (Codex 26.11)
        if (p.reenter && !p.stake) revert BadLimit();
        address pool = p.pool;
        if (all.length > 1) {
            address best = meter.bestAlternate(all, half, p.pricePool, type(int256).min);
            if (best != address(0)) pool = best;
        }
        tokenId = _enter(
            _caller(), pool, half, t0, t1, b0, b1, p.amount0Min, p.amount1Min, p.stake, p.maxLossBps, p.graceSeconds
        );
        _settle(tokenId, all, pool, p.pricePool, p.reenter, 0);
        if (p.exitToken != address(0) && p.exitToken != t0 && p.exitToken != t1) revert BadSwapPool();
        _exitToken[tokenId] = p.exitToken;
        _sendNew(t0, _caller(), b0);
        _sendNew(t1, _caller(), b1);
    }

    // ---- called by the guard on itself (through its fallback), never by anyone else ----

    /// @dev The guard decided a move (see PositionGuard._maybeMove); it runs here, on the guard's state.
    function moveExec(uint256 tokenId, address target, int24 half) external {
        if (msg.sender != address(this)) revert NotOwner();
        _move(tokenId, _guarded[tokenId], target, half, alternates[tokenId]);
    }

    /// @dev Called by the guard on itself: puts a parked plan's coins into `pool` as a new position with
    ///      the plan's settings (compounding included). What the range does not take goes to the owner.
    ///      v2: never while the price is past the owner's price-exit limits (that exit is for good).
    function enterParked(uint256 id, address pool) external {
        if (msg.sender != address(this)) revert NotOwner();
        _limitsHold(pool);
        Park memory k = _parked[id];
        address[] memory all = alternates[id];
        address via = _pricePool[id];
        uint16 netExit = _netExitBps[id];
        uint32 grace = _rangeWatch[id].grace;
        address safe = _exitToken[id];
        _unpark(id, k);
        _forget(id);
        // everything on the guard except this plan's coins
        uint256 b0 = IERC20(k.token0).balanceOf(address(this)) - k.bal0;
        uint256 b1 = IERC20(k.token1).balanceOf(address(this)) - k.bal1;
        uint256 newId = _enter(k.owner, pool, k.half, k.token0, k.token1, b0, b1, 0, 0, k.stake, k.maxLossBps, grace);
        _limitsHold(pool); // its own swap must not have carried the price past them
        _settle(newId, all, pool, via, true, netExit);
        _exitToken[newId] = safe;
        _carryCompound(id, newId, k.owner);
        _sendNew(k.token0, k.owner, b0);
        _sendNew(k.token1, k.owner, b1);
        emit Reentered(id, newId, pool);
    }

    /// @dev The owner's compounding setting follows the position to its new NFT (move, going back in).
    function _carryCompound(uint256 from, uint256 to, address owner) internal {
        Compound memory c = _compound[from];
        delete _compound[from];
        if (c.min > 0 && c.owner == owner) {
            _compound[to] = c;
            _compoundAt[to] = uint64(block.timestamp);
            emit CompoundSet(to, c.min);
        }
    }

    /// @dev v2: new exposure (going back in, moving) only while the owner's price exit stands clear: no first
    ///      sighting still waiting for its confirmation (a stale one, past PRICE_STALE, no longer counts), and
    ///      neither the average nor the current price past a limit.
    function _limitsHold(address pool) internal view {
        PriceExit memory x = _px;
        if (!x.on) return;
        int24 avg = _twapTick(pool);
        (, int24 spot,,,,) = ICLPool(pool).slot0();
        bool pending = x.seenAt != 0 && block.timestamp <= x.seenAt + PRICE_STALE;
        if (pending || avg <= x.below || avg >= x.above || spot <= x.below || spot >= x.above) revert Pushed();
    }

    /// @dev Closes the position into the guard and opens one of the same width around the price in
    ///      `target`, staked and guarded with the same settings. The old pool becomes an alternate.
    ///      AERO earned and whatever the new range does not take go straight to the owner.
    function _move(uint256 tokenId, Guarded memory g, address target, int24 half, address[] memory alts) internal {
        uint16 maxLoss = g.maxLossBps;
        uint16 netExit = _netExitBps[tokenId];
        uint32 grace = _rangeWatch[tokenId].grace;
        address via = _pricePool[tokenId];
        bool re = _reenterOn[tokenId];
        address safe = _exitToken[tokenId];
        (address t0, address t1) = _poolTokens(target);
        _limitsHold(g.pool); // a breach in the pool it sits in is the check's to confirm, not a move's to erase
        _limitsHold(target);
        // count only what this position returns, never coins that happen to sit on the guard
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));
        uint256 bA = aero.balanceOf(address(this));
        _close(tokenId, g, address(this));
        // a position that left its range holds one token: the entry swaps half of it first (Codex 26.11)
        uint256 newId = _enter(g.owner, target, half, t0, t1, b0, b1, 0, 0, true, maxLoss, grace);
        _limitsHold(target);
        _netExitBps[newId] = netExit;
        _pricePool[newId] = via;
        _reenterOn[newId] = re;
        _exitToken[newId] = safe;
        for (uint256 i = 0; i < alts.length; i++) {
            if (alts[i] == target) alts[i] = g.pool;
        }
        alternates[newId] = alts;
        _carryCompound(tokenId, newId, g.owner);
        _sendNew(t0, g.owner, b0);
        _sendNew(t1, g.owner, b1);
        if (address(aero) != t0 && address(aero) != t1) _sendNew(address(aero), g.owner, bA);
        emit Moved(tokenId, newId, target);
    }
}
