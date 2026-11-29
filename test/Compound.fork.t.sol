// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, console2} from "forge-std/Test.sol";
import {IGuard, GuardDeploy} from "./GuardAll.sol";
import {GuardCore} from "../src/GuardCore.sol";
import {INonfungiblePositionManager, IERC20, ICLGauge, ICLPool} from "../src/interfaces/IAero.sol";

interface IERC20A {
    function approve(address spender, uint256 amount) external returns (bool);
}

/// v1.3 compounding on a fork of Base after the Aero merge (new gauges with the 70-block early-unstake
/// penalty): the hourly check puts the AERO back into the same NFT, once a gap, only when safe.
contract CompoundForkTest is Test {
    address constant NPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address constant AERO = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SUGAR = 0x0AD09A66af0154a84e86F761313d02d0abB6edd5;
    address constant CL50 = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // WETH/USDC step 50 (his pool)
    address constant AERO_USDC = 0xD0Acf293547457Fb4fE9eE32CA93e89497626816; // AERO in the pair; prices AERO

    IGuard guard;
    address user = makeAddr("user");
    address proxy = makeAddr("callbackProxy");
    address reactive = makeAddr("reactiveContract");
    uint256 clock;
    uint256 blk;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC_URL", string("https://mainnet.base.org")), 63_450_000);
        guard = GuardDeploy.deploy(NPM, AERO, proxy, reactive, SUGAR);
        clock = vm.getBlockTimestamp();
        blk = block.number;
    }

    /// moves time and blocks together (0.2 s blocks on Base)
    function _skip(uint256 dt) internal {
        clock += dt;
        blk += dt * 5;
        vm.warp(clock);
        vm.roll(blk);
    }

    address[] alts;

    function _open(address pool, address pricePool) internal returns (uint256 id) {
        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        // ~$100 a side
        uint256 a0 = t0 == WETH ? 0.05e18 : t0 == AERO ? 200e18 : 100e6;
        uint256 a1 = t1 == WETH ? 0.05e18 : t1 == AERO ? 200e18 : 100e6;
        deal(t0, user, a0);
        deal(t1, user, a1);
        vm.startPrank(user);
        IERC20A(t0).approve(address(guard), type(uint256).max);
        IERC20A(t1).approve(address(guard), type(uint256).max);
        id = guard.open(
            GuardCore.OpenParams({
                pool: pool,
                amount0: a0,
                amount1: a1,
                halfWidth: 20,
                amount0Min: 0,
                amount1Min: 0,
                stake: true,
                graceSeconds: 0,
                maxLossBps: 0,
                alternates: alts,
                pricePool: pricePool,
                reenter: false,
                exitToken: address(0)
            })
        );
        vm.stopPrank();
    }

    function _check() internal returns (uint256 gasUsed) {
        vm.prank(proxy);
        uint256 g0 = gasleft();
        guard.checkByReactive{gas: 3_000_000}(reactive); // GuardReactive.CHECK_GAS
        gasUsed = g0 - gasleft();
    }

    function _liq(uint256 id) internal view returns (uint128 l) {
        (,,,,,,, l,,,,) = INonfungiblePositionManager(NPM).positions(id);
    }

    function _earned(uint256 id) internal view returns (uint256) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        return ICLGauge(ICLPool(_pool(id)).gauge()).earned(address(guard), ids);
    }

    function _pool(uint256 id) internal view returns (address) {
        (address o,, address p,,,,) = guard.guarded(id);
        o;
        return p;
    }

    function _compounds(address pool, address pricePool) internal {
        uint256 id = _open(pool, pricePool);
        vm.prank(user);
        guard.setCompound(id, 1e15);
        _skip(21 hours);
        uint256 earned = _earned(id);
        console2.log("AERO earned in 21 h:", earned);
        assertGt(earned, 1e15, "fork accrues AERO");

        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        uint128 l0 = _liq(id);
        uint256 u0 = IERC20(t0).balanceOf(user);
        uint256 u1 = IERC20(t1).balanceOf(user);
        (,, uint256 aeroBefore) = guard.standing(id);
        assertGt(aeroBefore, 0, "standing counts the AERO held back");

        vm.recordLogs();
        uint256 gasUsed = _check();
        console2.log("check gas with compound:", gasUsed);

        uint128 l1 = _liq(id);
        assertGt(l1, l0, "liquidity grew");
        assertEq(INonfungiblePositionManager(NPM).ownerOf(id), ICLPool(pool).gauge(), "staked again");
        (,, uint64 at) = guard.compoundOf(id);
        assertEq(at, clock, "compound recorded");
        console2.log("liquidity +bps:", uint256(l1 - l0) * 10_000 / l0);
        console2.log("leftover to owner t0/t1:", IERC20(t0).balanceOf(user) - u0, IERC20(t1).balanceOf(user) - u1);
        // nothing stays on the guard
        assertEq(IERC20(t0).balanceOf(address(guard)), 0, "no token0 left on the guard");
        assertEq(IERC20(t1).balanceOf(address(guard)), 0, "no token1 left on the guard");
        assertEq(IERC20(AERO).balanceOf(address(guard)), 0, "no AERO left on the guard");
        assertLt(gasUsed, 2_950_000, "fits the Reactive CHECK_GAS");

        // an hour later: within the gap, nothing happens
        _skip(1 hours);
        _check();
        assertEq(_liq(id), l1, "no second compound within 20 h");
    }

    function test_compound_aeroInThePair_oneSwap() public {
        _compounds(AERO_USDC, address(0));
    }

    function test_compound_wethUsdc_viaPricePool_twoSwaps() public {
        _compounds(CL50, AERO_USDC);
    }

    /// the check with an alternate pool snapshot before the compound still fits CHECK_GAS
    function test_compound_withAnAlternate_fitsTheCallback() public {
        alts.push(0x2A430bEbD2082d8e05D56d64DEDE8944279bbC24); // WETH/USDC step 100
        uint256 id = _open(CL50, AERO_USDC);
        vm.prank(user);
        guard.setCompound(id, 1e15);
        _skip(21 hours);
        uint128 l0 = _liq(id);
        uint256 gasUsed = _check();
        console2.log("check gas with an alternate + compound:", gasUsed);
        assertGt(_liq(id), l0, "compounded");
        assertLt(gasUsed, 2_950_000);
    }

    /// v1.2 left an NFT's earlier fees on the guard when staking it; now they go to the owner
    function test_deposit_sendsEarlierFeesToTheOwner_andResetsCompounding() public {
        uint256 id = _open(AERO_USDC, address(0));
        vm.prank(user);
        guard.setCompound(id, 1e15);
        vm.prank(user);
        guard.withdraw(id);
        // unstaked, the NFT earns fees from trades through its range
        Pusher p = new Pusher();
        bool usdc0 = USDC == ICLPool(AERO_USDC).token0();
        deal(USDC, address(p), 20_000e6);
        p.swap(AERO_USDC, usdc0, 20_000e6);
        deal(AERO, address(p), 100_000e18);
        p.swap(AERO_USDC, !usdc0, IERC20(AERO).balanceOf(address(p)));
        uint256 ua = IERC20(AERO).balanceOf(user);
        uint256 uu = IERC20(USDC).balanceOf(user);
        vm.startPrank(user);
        INonfungiblePositionManager(NPM).approve(address(guard), id);
        guard.deposit(id, true, 0);
        vm.stopPrank();
        assertEq(IERC20(AERO).balanceOf(address(guard)), 0, "no AERO fees left on the guard");
        assertEq(IERC20(USDC).balanceOf(address(guard)), 0, "no USDC fees left on the guard");
        (, uint96 m,) = guard.compoundOf(id);
        assertEq(m, 0, "compounding starts off again");
        assertGt(IERC20(AERO).balanceOf(user) + IERC20(USDC).balanceOf(user), ua + uu, "the owner got the fees");
    }

    function test_clearingThePricePool_turnsCompoundingOff_soTheReviewPaysAgain() public {
        uint256 id = _open(CL50, AERO_USDC);
        vm.prank(user);
        guard.setCompound(id, 1e15);
        vm.prank(user);
        guard.setPricePool(id, address(0));
        (, uint96 m,) = guard.compoundOf(id);
        assertEq(m, 0);
        _skip(21 hours);
        uint256 a0 = IERC20(AERO).balanceOf(user);
        vm.prank(user);
        guard.review(id);
        assertGt(IERC20(AERO).balanceOf(user), a0, "paid out at once, no three-day wait");
    }

    function test_compound_leftoversStayInTheStanding() public {
        uint256 id = _open(CL50, AERO_USDC);
        vm.prank(user);
        guard.setCompound(id, 1e15);
        _skip(21 hours);
        (,,,,,, uint256 paid0) = guard.guarded(id);
        _check();
        (,,,,,, uint256 paid1) = guard.guarded(id);
        assertGt(paid1, paid0, "leftover paid to the owner counted as AERO paid");
    }

    function test_compound_off_reviewStillPaysAero() public {
        uint256 id = _open(AERO_USDC, address(0));
        _skip(21 hours);
        uint128 l0 = _liq(id);
        _check();
        assertEq(_liq(id), l0, "no compound when off");
        uint256 a0 = IERC20(AERO).balanceOf(user);
        vm.prank(user);
        guard.review(id);
        assertGt(IERC20(AERO).balanceOf(user), a0, "review paid AERO as in v1.2");
    }

    function test_compound_on_reviewHoldsAeroBack_thenPaysAfterThreeDays() public {
        uint256 id = _open(CL50, AERO_USDC);
        vm.prank(user);
        guard.setCompound(id, 1e15);
        _skip(21 hours);
        uint256 a0 = IERC20(AERO).balanceOf(user);
        vm.prank(user);
        guard.review(id);
        assertEq(IERC20(AERO).balanceOf(user), a0, "AERO waits for the compound");
        // no compound for 3 days (min too high to reach): the review pays out again
        vm.prank(user);
        guard.setCompound(id, type(uint96).max);
        _skip(3 days + 1);
        vm.prank(user);
        guard.review(id);
        assertGt(IERC20(AERO).balanceOf(user), a0, "fallback payout after 3 days");
    }

    function test_compound_waitsOutThePenaltyWindow() public {
        uint256 id = _open(AERO_USDC, address(0));
        vm.prank(user);
        guard.setCompound(id, 1e15);
        // time passes (gap met) but fewer than 70 blocks since the deposit
        clock += 21 hours;
        vm.warp(clock);
        vm.roll(blk + 10);
        uint128 l0 = _liq(id);
        _check();
        assertEq(_liq(id), l0, "no compound inside minStakeBlocks");
    }

    function test_compound_skipsWhenTheGuardHasDeferredAero() public {
        uint256 id = _open(AERO_USDC, address(0));
        vm.prank(user);
        guard.setCompound(id, 1e15);
        _skip(21 hours);
        address gauge = ICLPool(AERO_USDC).gauge();
        vm.mockCall(gauge, abi.encodeWithSelector(ICLGauge.deferredEmissions.selector, address(guard)), abi.encode(1));
        uint128 l0 = _liq(id);
        _check();
        assertEq(_liq(id), l0, "deferred AERO of the guard: no compound");
    }

    function test_compound_onlyOwner_andOnlyStaked_andNeedsPricePool() public {
        uint256 id = _open(CL50, address(0));
        vm.expectRevert(GuardCore.NotOwner.selector);
        guard.setCompound(id, 1e15);
        vm.prank(user);
        vm.expectRevert(GuardCore.BadPricePool.selector);
        guard.setCompound(id, 1e15);
    }

    function test_compound_onlyTheGuardRunsTheStep() public {
        uint256 id = _open(AERO_USDC, address(0));
        vm.expectRevert(GuardCore.NotOwner.selector);
        IGuardStep(address(guard)).compoundStep(id);
    }

    function test_compound_settingDoesNotFollowTheNftToAnotherOwner() public {
        uint256 id = _open(AERO_USDC, address(0));
        vm.prank(user);
        guard.setCompound(id, 1e15);
        vm.prank(user);
        guard.withdraw(id);
        // the NFT changes hands and comes back to the guard under its new owner
        address other = makeAddr("other");
        vm.prank(user);
        INonfungiblePositionManager(NPM).transferFrom(user, other, id);
        // the setting is still stored, but for `user`: under `other` it does nothing
        (address o,,) = guard.compoundOf(id);
        assertEq(o, user);
    }

    function test_compound_pushedPrice_noCompound() public {
        uint256 id = _open(AERO_USDC, address(0));
        vm.prank(user);
        guard.setCompound(id, 1e15);
        _skip(21 hours);
        // a big buy right before the check moves spot far from the 30-minute average
        Pusher p = new Pusher();
        deal(USDC, address(p), 2_000_000e6);
        (, int24 before,,,,) = ICLPool(AERO_USDC).slot0();
        p.swap(AERO_USDC, USDC == ICLPool(AERO_USDC).token0(), 2_000_000e6);
        (, int24 afterPush,,,,) = ICLPool(AERO_USDC).slot0();
        console2.log("spot tick before / after push:");
        console2.logInt(before);
        console2.logInt(afterPush);
        uint128 l0 = _liq(id);
        _check();
        assertEq(_liq(id), l0, "pushed pool: no compound");
    }
}

interface IGuardStep {
    function compoundStep(uint256 tokenId) external;
}

contract Pusher {
    function swap(address pool, bool zeroForOne, uint256 amountIn) external {
        ICLPool(pool)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341,
                ""
            );
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        address token = a0 > 0 ? ICLPool(msg.sender).token0() : ICLPool(msg.sender).token1();
        IERC20(token).transfer(msg.sender, uint256(a0 > 0 ? a0 : a1));
    }
}
