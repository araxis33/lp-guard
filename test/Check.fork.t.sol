// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, console2} from "forge-std/Test.sol";
import {PositionGuard} from "../src/PositionGuard.sol";
import {IGuard, GuardDeploy} from "./GuardAll.sol";
import {GuardCore} from "../src/GuardCore.sol";
import {PoolMath} from "../src/lib/PoolMath.sol";
import {INonfungiblePositionManager, IERC20, ISugarHelper} from "../src/interfaces/IAero.sol";
import {Swapper} from "./Review.fork.t.sol";

interface IERC20Approve2 {
    function approve(address spender, uint256 amount) external returns (bool);
}

/// The hourly check on a fork of Base mainnet: snapshots for the net rule, and the close after a
/// position's price has stayed out of range for its grace period.
contract CheckForkTest is Test {
    address constant NPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address constant AERO = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant POOL = 0xc85D5CB72d1aaD6f152A8decAd228AE4A59Ac9B3; // AERO/WETH CL200
    address constant SUGAR = 0x0AD09A66af0154a84e86F761313d02d0abB6edd5;

    IGuard guard;
    address user = makeAddr("user");
    address proxy = makeAddr("callbackProxy");
    address reactive = makeAddr("reactiveContract");
    uint256 clock;

    function setUp() public {
        vm.createSelectFork(
            vm.envOr("BASE_RPC_URL", string("https://base-rpc.publicnode.com")),
            vm.envOr("FORK_BLOCK", uint256(56_197_000))
        );
        guard = GuardDeploy.deploy(NPM, AERO, proxy, reactive, SUGAR);
        clock = vm.getBlockTimestamp();
    }

    function _skip(uint256 dt) internal {
        clock += dt;
        vm.warp(clock);
    }

    function _open(uint16 halfWidth, uint32 grace) internal returns (uint256 id) {
        deal(AERO, user, 1_000e18);
        deal(WETH, user, 1e18);
        vm.startPrank(user);
        IERC20Approve2(AERO).approve(address(guard), type(uint256).max);
        IERC20Approve2(WETH).approve(address(guard), type(uint256).max);
        id = guard.open(
            GuardCore.OpenParams({
                pool: POOL,
                amount0: 1_000e18,
                amount1: 1e18,
                halfWidth: halfWidth,
                amount0Min: 0,
                amount1Min: 0,
                stake: true,
                graceSeconds: grace,
                maxLossBps: 0,
                alternates: new address[](0),
                pricePool: address(0),
                reenter: false,
                exitToken: address(0)
            })
        );
        vm.stopPrank();
    }

    function _tick() internal view returns (int24 t) {
        (bool ok, bytes memory ret) = POOL.staticcall(abi.encodeWithSignature("slot0()"));
        require(ok, "slot0");
        (, t) = abi.decode(ret, (uint160, int24));
    }

    /// Trades the price to `target` (token0 = AERO, token1 = WETH; WETH in moves the tick up). The swap
    /// stops at the target price, so the move does not depend on the pool's depth on this block.
    function _sqrtP() internal view returns (uint160 p) {
        (bool ok, bytes memory ret) = POOL.staticcall(abi.encodeWithSignature("slot0()"));
        require(ok, "slot0");
        (p,) = abi.decode(ret, (uint160, int24));
    }

    function _pushTo(uint160 target) internal {
        uint160 now_ = _sqrtP();
        if (target == now_) return;
        bool aeroIn = target < now_;
        Swapper s = new Swapper();
        deal(aeroIn ? AERO : WETH, address(s), 1e30);
        s.swapTo(POOL, aeroIn, 1e30, target);
        assertEq(_sqrtP(), target, "the push must land exactly on its price");
    }

    function _push(int24 ticks) internal {
        _pushTo(ISugarHelper(SUGAR).getSqrtRatioAtTick(_tick() + ticks));
    }

    function _check() internal {
        vm.prank(proxy);
        guard.checkByReactive(reactive);
    }

    function test_check_onlyFromTheProxy_andTheReactiveContract() public {
        _open(5, 3 hours);
        vm.expectRevert();
        guard.checkByReactive(reactive);
        vm.prank(proxy);
        vm.expectRevert();
        guard.checkByReactive(makeAddr("stranger"));
    }

    function test_check_keepsAnHourlySnapshot_soSwingsAreMeasuredWithinHours() public {
        _open(5, 3 hours);
        assertEq(guard.meter().snapsOf(POOL).length, 1, "a snapshot is kept at the deposit");
        _check();
        assertEq(guard.meter().snapsOf(POOL).length, 1, "not twice within the hour");
        _push(100);
        _skip(1 hours);
        _check();
        _push(-100);
        _skip(1 hours);
        uint256 g0 = gasleft();
        _check();
        console2.log("gas for the hourly check of one position:", g0 - gasleft());
        PoolMath.Snap[] memory s = guard.meter().snapsOf(POOL);
        assertEq(s.length, 3, "three snapshots two hours after the deposit");
        assertGt(guard.meter().priceVariance(POOL), 0, "swings measured on the same day, not after three days");
    }

    function test_check_closesAfterTheGracePeriodOutOfRange_andSendsAllToTheOwner() public {
        uint256 id = _open(1, 3 hours);
        _push(600); // three tick spacings: out of a ±1-spacing range
        _skip(31 minutes); // the 30-minute average now sits at the new price
        _check();
        (uint32 grace, uint64 outSince) = guard.rangeWatch(id);
        assertEq(grace, 3 hours);
        assertEq(outSince, uint64(clock), "out of range noted");
        (address owner,,,,,,) = guard.guarded(id);
        assertEq(owner, user, "kept while the grace period runs");

        _skip(2 hours);
        _check();
        (owner,,,,,,) = guard.guarded(id);
        assertEq(owner, user, "still inside the grace period");

        uint256 wethBefore = IERC20(WETH).balanceOf(user);
        uint256 aeroBefore = IERC20(AERO).balanceOf(user);
        _skip(1 hours);
        uint256 g0 = gasleft();
        _check();
        console2.log("gas for an hourly check that closes:", g0 - gasleft());
        (owner,,,,,,) = guard.guarded(id);
        assertEq(owner, address(0), "closed after three hours out");
        assertEq(INonfungiblePositionManager(NPM).ownerOf(id), user, "empty NFT back");
        assertTrue(
            IERC20(WETH).balanceOf(user) > wethBefore || IERC20(AERO).balanceOf(user) > aeroBefore,
            "coins back to the owner"
        );
        assertEq(guard.reviewCount(), 0, "off the lists");
    }

    function test_check_priceComingBack_resetsTheClock() public {
        uint256 id = _open(1, 3 hours);
        uint160 start = _sqrtP(); // the exact price the position opened at
        _push(600); // three tick spacings: out of a ±1-spacing range
        _skip(31 minutes);
        _check();
        (, uint64 outSince) = guard.rangeWatch(id);
        assertGt(outSince, 0, "out");

        _pushTo(start); // AERO sold back in: the price returns to where the position opened
        _skip(31 minutes);
        _check();
        (, outSince) = guard.rangeWatch(id);
        int24 avg = PoolMath.twapTick(POOL);
        (,,,,, int24 lower, int24 upper,,,,,) = INonfungiblePositionManager(NPM).positions(id);
        assertTrue(avg >= lower && avg < upper, "the push back must land inside the range");
        assertEq(outSince, 0, "back inside: the clock starts over");
    }

    function test_check_withoutGrace_neverCloses() public {
        uint256 id = _open(1, 0);
        _push(600); // three tick spacings: out of a ±1-spacing range
        _skip(31 minutes);
        _check();
        _skip(5 hours);
        _check();
        (address owner,,,,,,) = guard.guarded(id);
        assertEq(owner, user, "grace 0: the hourly check only takes snapshots");
    }
}
