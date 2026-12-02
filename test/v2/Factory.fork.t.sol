// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {IGuard} from "../GuardAll.sol";
import {GuardCore} from "../../src/GuardCore.sol";
import {PositionGuard} from "../../src/PositionGuard.sol";
import {GuardExt} from "../../src/GuardExt.sol";
import {GuardCompound} from "../../src/GuardCompound.sol";
import {GuardMeter} from "../../src/GuardMeter.sol";
import {GuardFactory, IReactBridge, IERC20 as IReact} from "../../src/v2/GuardFactory.sol";
import {TimerHub} from "../../src/v2/TimerHub.sol";
import {IReactiveBridge} from "../../src/v2/GuardTimer.sol";
import {ICLPool, IERC20, INonfungiblePositionManager, ISugarHelper} from "../../src/interfaces/IAero.sol";
import {MockSystemV2} from "./Timer.t.sol";

/// The v2 functions a guard answers to (through its fallback), on top of v1's.
interface IGuardV2T is IGuard {
    function initialize(address user, address timer) external;
    function user() external view returns (address);
    function factory() external view returns (address);
    function timer() external view returns (address);
    function retired() external view returns (bool);
    function setPriceExit(int24 below, int24 above, bool on) external;
    function priceExit() external view returns (int24, int24, bool, uint64);
    function checkNow() external;
    function withdrawReserve(uint256 amount) external;
    function freeReserve() external view returns (uint256);
    function sendToClock(uint256 amount) external payable;
    function takeReact() external;
}

interface IAllow {
    function allowance(address, address) external view returns (uint256);
}

interface ICLGaugeV {
    function voter() external view returns (address);
}

/// Stands in for KyberSwap: takes ETH, hands out REACT it holds.
contract MockRouter {
    IERC20 immutable react;

    constructor(IERC20 r) {
        react = r;
    }

    function swap(address to, uint256 amount) external payable {
        react.transfer(to, amount);
    }
}

/// Stands in for the REACT bridge on Base: pulls the REACT, keeps the fee it needs, refunds the rest.
contract MockBridge is IReactBridge {
    IERC20 immutable react;
    uint256 public constant FEE = 0.00001 ether;
    address public lastRecipient;
    uint256 public lastAmount;
    address public lastSender;

    constructor(IERC20 r) {
        react = r;
    }

    uint256 public lastId;

    function bridge(uint256 uniqueish, address recipient, uint256 amount) external payable {
        require(msg.value >= FEE, "fee");
        lastId = uniqueish;
        react.transferFrom(msg.sender, address(this), amount);
        lastRecipient = recipient;
        lastAmount = amount;
        lastSender = msg.sender;
        (bool ok,) = msg.sender.call{value: msg.value - FEE}("");
        require(ok, "refund");
    }
}

contract Seller2 {
    function sell(address pool, address token, bool zeroForOne) external {
        ICLPool(pool).swap(
            address(this),
            zeroForOne,
            int256(IERC20(token).balanceOf(address(this))),
            zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341,
            abi.encode(token)
        );
    }

    /// Sells until the pool's price reaches `limit` (or the balance runs out).
    function sellTo(address pool, address token, bool zeroForOne, uint160 limit) external {
        ICLPool(pool).swap(
            address(this), zeroForOne, int256(IERC20(token).balanceOf(address(this))), limit, abi.encode(token)
        );
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        address t = abi.decode(data, (address));
        IERC20(t).transfer(msg.sender, uint256(a0 > 0 ? a0 : a1));
    }
}

/// v2 on a fork of Base: one guard per position made by the factory in one call, paid by its owner only.
contract FactoryForkTest is Test {
    address constant NPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address constant AERO = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SUGAR = 0x0AD09A66af0154a84e86F761313d02d0abB6edd5;
    address constant REACT = 0xeDAcC73AE9f73235934f72a43388404E4a2C4A24;
    address constant CL50 = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // WETH/USDC, step 50
    address constant CL100 = 0x2A430bEbD2082d8e05D56d64DEDE8944279bbC24; // WETH/USDC, step 100
    address constant AERO_USDC = 0xD0Acf293547457Fb4fE9eE32CA93e89497626816;
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;

    GuardFactory factory;
    TimerHub hub;
    MockRouter router;
    MockBridge bridge;
    address implementation;
    address proxy = makeAddr("proxy");
    address user = makeAddr("user");
    address stranger = makeAddr("stranger");
    uint256 clock;
    uint32 grace = 3 hours; // the out-of-range close of the positions the tests open

    uint256 constant CHECK_ETH = 0.0005 ether;
    uint256 constant SWAP_ETH = 0.0001 ether;
    uint256 constant REACT_OUT = 99 ether;

    function setUp() public {
        vm.createSelectFork(
            vm.envOr("BASE_RPC_URL", string("https://base-rpc.publicnode.com")),
            vm.envOr("FORK_BLOCK", uint256(56_197_000))
        );
        clock = vm.getBlockTimestamp();
        GuardMeter meter = new GuardMeter(NPM, AERO, SUGAR);
        GuardExt ext = new GuardExt(NPM, AERO, proxy, address(0), SUGAR, address(meter));
        GuardCompound comp = new GuardCompound(NPM, AERO, proxy, address(0), SUGAR, address(meter));
        implementation =
            address(new PositionGuard(NPM, AERO, proxy, address(0), SUGAR, address(meter), address(ext), address(comp)));
        router = new MockRouter(IERC20(REACT));
        deal(REACT, address(router), 1_000_000 ether);
        bridge = new MockBridge(IERC20(REACT));
        // the callback proxy's ledger: nothing owed (the real proxy answers debt(guard) the same way)
        vm.mockCall(proxy, abi.encodeWithSignature("debt(address)"), abi.encode(uint256(0)));
        // the hub lives on Reactive; here it only has to agree with the factory on timer addresses
        vm.etch(SYSTEM, address(new MockSystemV2()).code);
        address predictedFactory = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        hub = new TimerHub(8453, predictedFactory, 0.1 ether, 2 ether, IReactiveBridge(makeAddr("rbridge")));
        factory = new GuardFactory(
            GuardFactory.Config({
                implementation: implementation,
                hub: address(hub),
                timerCodeHash: hub.timerCodeHash(),
                react: IReact(REACT),
                bridge: bridge,
                router: address(router),
                minCheckReserve: 0.0001 ether,
                minReact: 3 ether
            })
        );
        assertEq(address(factory), predictedFactory);
    }

    function _funding(uint32 every) internal view returns (GuardFactory.Funding memory) {
        return GuardFactory.Funding({
            checkEvery: every,
            checkEth: CHECK_ETH,
            swapEth: SWAP_ETH,
            swapData: abi.encodeCall(MockRouter.swap, (address(factory), REACT_OUT)),
            minReact: REACT_OUT
        });
    }

    function _params(uint256 weth, uint256 usdc) internal view returns (GuardCore.OpenParams memory p) {
        address[] memory alts = new address[](1);
        alts[0] = CL100;
        p = GuardCore.OpenParams({
            pool: CL50,
            amount0: weth,
            amount1: usdc,
            halfWidth: 20,
            amount0Min: 0,
            amount1Min: 0,
            stake: true,
            graceSeconds: grace,
            maxLossBps: 0,
            alternates: alts,
            pricePool: AERO_USDC,
            reenter: false,
            exitToken: USDC
        });
    }

    /// Door 1 as the page does it: approve the coins to the guard address the factory names in advance, then one call.
    function _openFor(address who, uint256 weth, uint256 usdc) internal returns (IGuardV2T g, uint256 id) {
        (address next,) = factory.nextGuard(who);
        deal(WETH, who, weth);
        deal(USDC, who, usdc);
        vm.deal(who, 1 ether);
        vm.startPrank(who);
        IERC20(WETH).approve(next, weth);
        IERC20(USDC).approve(next, usdc);
        uint256 g0 = gasleft();
        (address gAddr, uint256 tokenId) =
            factory.openFor{value: CHECK_ETH + SWAP_ETH + 0.0001 ether}(_params(weth, usdc), _funding(1 hours));
        console2.log("openFor gas:", g0 - gasleft());
        vm.stopPrank();
        assertEq(gAddr, next, "the guard is where the page was told it would be");
        return (IGuardV2T(gAddr), tokenId);
    }

    function _check(IGuardV2T g) internal {
        address t = g.timer();
        vm.prank(proxy);
        g.checkByReactive{gas: 3_000_000}(t);
    }

    function _skip(uint256 dt) internal {
        clock += dt;
        vm.warp(clock);
    }

    // ---- door 1 ----

    function test_openFor_oneCall_guardForThisPositionOnly_paidByTheOwner() public {
        uint256 ethBefore = 1 ether;
        vm.recordLogs();
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        (address owner,, address pool,,,,) = g.guarded(id);
        assertEq(owner, user);
        assertEq(pool, CL50);
        assertEq(g.user(), user);
        assertEq(g.factory(), address(factory));
        assertEq(factory.ownerOf(address(g)), user);
        // the clock's address on Reactive agrees on both sides
        assertEq(g.timer(), hub.timerAddress(address(g)));
        assertEq(g.timer(), factory.timerAddress(address(g)));
        // its own ETH for its own callbacks; its own REACT bridged straight to its own clock, BY the guard (so a
        // failed delivery comes back to this guard, never to the factory)
        assertEq(bridge.lastRecipient(), g.timer());
        assertEq(bridge.lastAmount(), REACT_OUT);
        assertEq(bridge.lastSender(), address(g));
        // the caller paid check ETH + swap ETH + the bridge's fee; what the fee did not need came back to them,
        // not into the guard's billable reserve
        assertEq(user.balance, ethBefore - CHECK_ETH - SWAP_ETH - bridge.FEE());
        assertEq(address(g).balance, CHECK_ETH);
        assertEq(address(factory).balance, 0);
        assertEq(IERC20(REACT).balanceOf(address(factory)), 0);
        assertEq(IERC20(REACT).balanceOf(address(g)), 0);
        assertEq(IAllow(WETH).allowance(user, address(g)), 0, "no allowance left over");
        // GuardCreated carries what the hub needs
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(factory) && uint256(logs[i].topics[0]) == hub.GUARD_CREATED()) {
                assertEq(address(uint160(uint256(logs[i].topics[1]))), user);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), address(g));
                assertEq(address(uint160(uint256(logs[i].topics[3]))), g.timer());
                (uint32 every, bool gone) = abi.decode(logs[i].data, (uint32, bool));
                assertEq(every, 1 hours);
                assertFalse(gone);
                seen = true;
            }
        }
        assertTrue(seen);
        // a second position gets a second guard with its own clock
        (IGuardV2T g2,) = _openFor(user, 0.05e18, 150e6);
        assertTrue(address(g2) != address(g));
        assertTrue(g2.timer() != g.timer());
    }

    function test_openFor_refusesBadPeriodTooLittleEthTooLittleReact() public {
        (address next,) = factory.nextGuard(user);
        deal(WETH, user, 0.1e18);
        vm.deal(user, 1 ether);
        vm.startPrank(user);
        IERC20(WETH).approve(next, 0.1e18);
        GuardFactory.Funding memory f = _funding(30 minutes);
        vm.expectRevert(GuardFactory.BadPeriod.selector);
        factory.openFor{value: 0.001 ether}(_params(0.1e18, 0), f);
        f = _funding(1 hours);
        f.checkEth = 0.00001 ether;
        vm.expectRevert(GuardFactory.TooLittleEth.selector);
        factory.openFor{value: 0.001 ether}(_params(0.1e18, 0), f);
        f = _funding(1 hours);
        f.swapData = abi.encodeCall(MockRouter.swap, (address(factory), 1 ether));
        f.minReact = 0;
        vm.expectRevert(abi.encodeWithSelector(GuardFactory.TooLittleReact.selector, 1 ether));
        factory.openFor{value: 0.001 ether}(_params(0.1e18, 0), f);
        vm.stopPrank();
    }

    // ---- door 2 ----

    function test_depositFor_protectsAnNftTheCallerAlreadyHas() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        vm.prank(user);
        g.withdraw(id); // the NFT is back in the user's wallet, the first guard retires
        assertTrue(g.retired());
        (address next,) = factory.nextGuard(user);
        vm.startPrank(user);
        INonfungiblePositionManager(NPM).approve(next, id);
        address g2 = factory.depositFor{value: CHECK_ETH + SWAP_ETH + 0.0001 ether}(id, true, 3 hours, _funding(2 hours));
        vm.stopPrank();
        assertEq(g2, next);
        (address owner,,,,,,) = IGuardV2T(g2).guarded(id);
        assertEq(owner, user);
        assertEq(INonfungiblePositionManager(NPM).ownerOf(id) != user, true);
    }

    // ---- nobody but the owner ----

    function test_strangers_cannotUseSomeoneElsesGuardOrCoins() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        // the user's approval to their NEXT guard cannot be spent by anyone else's call
        (address next,) = factory.nextGuard(user);
        deal(WETH, user, 1e18);
        vm.prank(user);
        IERC20(WETH).approve(next, 1e18);
        vm.deal(stranger, 1 ether);
        vm.startPrank(stranger);
        // the stranger's openFor makes the STRANGER's guard, which pulls from the stranger only
        vm.expectRevert();
        factory.openFor{value: 0.001 ether}(_params(1e18, 0), _funding(1 hours));
        // straight calls into the user's guard
        GuardCore.OpenParams memory p = _params(0, 0);
        vm.expectRevert(GuardCore.Full.selector); // the user's guard is taken; refused before anything moves
        g.open(p);
        vm.expectRevert(GuardCore.NotGuarded.selector);
        g.initialize(stranger, stranger);
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.withdrawReserve(1);
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.setPriceExit(-1, 1, true);
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.withdraw(id);
        vm.stopPrank();
        assertEq(IERC20(WETH).balanceOf(user), 1e18, "the user's coins never moved");
        // the template itself can never be set up
        vm.expectRevert(GuardCore.NotGuarded.selector);
        IGuardV2T(implementation).initialize(stranger, stranger);
    }

    function test_callbacks_onlyFromTheProxy_withThisGuardsOwnTimer() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        (IGuardV2T other,) = _openFor(stranger, 0.1e18, 300e6);
        address t = g.timer();
        address otherTimer = other.timer();
        vm.startPrank(proxy);
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.checkByReactive(otherTimer); // another guard's clock
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.reviewByReactive(address(0));
        g.checkByReactive{gas: 3_000_000}(t);
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert();
        g.checkByReactive(t); // not through the proxy
    }

    // ---- reserve, retire, price exit ----

    function test_reserve_comesBackToTheOwner() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        uint256 all = address(g).balance;
        uint256 before = user.balance;
        vm.prank(user);
        g.withdrawReserve(CHECK_ETH);
        assertEq(user.balance, before + CHECK_ETH);
        assertEq(address(g).balance, all - CHECK_ETH);
    }

    /// Codex #9: what the proxy is owed is settled first, and asking for everything pays out what is free.
    function test_reserve_withDebt_freeReserveAndWithdrawAll() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        uint256 all = address(g).balance;
        vm.mockCall(proxy, abi.encodeWithSignature("debt(address)", address(g)), abi.encode(uint256(0.0001 ether)));
        assertEq(g.freeReserve(), all - 0.0001 ether);
        uint256 before = user.balance;
        vm.prank(user);
        vm.expectRevert(); // an exact amount that is not free is refused, never quietly cut
        g.withdrawReserve(all);
        vm.prank(user);
        g.withdrawReserve(type(uint256).max);
        assertEq(user.balance, before + all - 0.0001 ether);
        assertEq(proxy.balance, 0.0001 ether, "the debt went to the proxy");
    }

    function test_retired_onWithdraw_andNothingCanComeInAgain() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        vm.expectEmit(true, false, false, false, address(g));
        emit GuardCore.Retired(user);
        vm.prank(user);
        g.withdraw(id);
        assertTrue(g.retired());
        deal(WETH, user, 0.1e18);
        vm.startPrank(user);
        IERC20(WETH).approve(address(g), 0.1e18);
        vm.expectRevert(GuardCore.Retired_.selector);
        g.open(_params(0.1e18, 0));
        vm.stopPrank();
    }

    function test_priceExit_closesForGood_afterTwoChecks_toTheExitToken() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        (, int24 now_,,,,) = ICLPool(CL50).slot0();
        vm.prank(user);
        g.setPriceExit(now_ - 300, now_ + 100_000, true);
        // a real sell of WETH pushes the price under the lower limit
        Seller2 s = new Seller2();
        _push(s, CL50, now_ - 500);
        _push(s, CL100, now_ - 500); // a real move: the other pool of the pair goes along
        (, int24 low,,,,) = ICLPool(CL50).slot0();
        console2.log("price moved by ticks:", int256(now_) - int256(low));
        _skip(31 minutes); // the 30-minute average follows
        _check(g);
        (address owner,,,,,,) = g.guarded(id);
        assertEq(owner, user, "first sighting only marks it");
        (,,, uint64 seenAt) = g.priceExit();
        assertGt(seenAt, 0);
        uint256 usdcBefore = IERC20(USDC).balanceOf(user);
        uint256 wethBefore = IERC20(WETH).balanceOf(user);
        _skip(31 minutes);
        vm.recordLogs();
        uint256 g0 = gasleft();
        _check(g);
        console2.log("gas of the check that closes at the price limit:", g0 - gasleft());
        (owner,,,,,,) = g.guarded(id);
        assertEq(owner, address(0), "closed at the second check");
        // Codex #10: the conversion really happened: no WETH reached the owner, the USDC paid matches PaidOut
        assertEq(IERC20(WETH).balanceOf(user), wethBefore, "no WETH left unconverted");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool paid;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(g)) continue;
            assertTrue(logs[i].topics[0] != keccak256("ExitSwapFailed(uint256)"), "the exit swap went through");
            if (logs[i].topics[0] == keccak256("PaidOut(uint256,address,uint256,uint256)")) {
                (uint256 a0, uint256 a1) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(a0, 0);
                assertEq(a1, IERC20(USDC).balanceOf(user) - usdcBefore);
                assertGt(a1, 0);
                paid = true;
            }
        }
        assertTrue(paid, "PaidOut reports the real payout");
        assertTrue(g.retired(), "and the clock is told to stop");
    }

    /// Codex #7: a sample taken while the price is pushed counts for nothing, and a stale sighting starts over.
    function test_priceExit_pushedSampleIgnored_staleSightingStartsOver() public {
        grace = 0; // only the price exit may close here (out of range for hours would close it too)
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        (, int24 now_,,,,) = ICLPool(CL50).slot0();
        vm.prank(user);
        g.setPriceExit(now_ - 300, now_ + 100_000, true);
        Seller2 s = new Seller2();
        _push(s, CL50, now_ - 500);
        _push(s, CL100, now_ - 500);
        _skip(1 minutes); // spot is far below, the 30-minute average has not followed: pushed
        _check(g);
        (,,, uint64 seenAt) = g.priceExit();
        assertEq(seenAt, 0, "a pushed price is not a sighting");
        _skip(30 minutes);
        _check(g);
        (,,, seenAt) = g.priceExit();
        assertGt(seenAt, 0, "first real sighting");
        _skip(7 hours); // the next check came too late: the sighting is stale
        _check(g);
        (address owner,,,,,,) = g.guarded(id);
        assertEq(owner, user, "a stale sighting does not close");
        (,,, uint64 seen2) = g.priceExit();
        assertGt(seen2, seenAt, "it starts over");
        _skip(31 minutes);
        _check(g);
        (owner,,,,,,) = g.guarded(id);
        assertEq(owner, address(0), "two fresh sightings close");
    }

    // ---- Codex #8: one position per guard; a manual close retires it ----

    function test_onePositionPerGuard_directOpenRefused() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        deal(WETH, user, 0.1e18);
        deal(USDC, user, 300e6);
        vm.startPrank(user);
        IERC20(WETH).approve(address(g), 0.1e18);
        IERC20(USDC).approve(address(g), 300e6);
        vm.expectRevert(GuardCore.Full.selector);
        g.open(_params(0.1e18, 300e6));
        vm.stopPrank();
    }

    function test_ownerReviewThatCloses_retiresTheGuard() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        vm.prank(user);
        g.setMaxLoss(id, 1); // 0.01%: any real price move puts it behind holding
        Seller2 s = new Seller2();
        deal(WETH, address(s), 3_000e18);
        s.sell(CL50, WETH, true);
        _skip(31 minutes);
        vm.prank(user);
        g.review{gas: 6_000_000}(id);
        (address owner,,,,,,) = g.guarded(id);
        assertEq(owner, address(0), "the review closed it");
        assertTrue(g.retired(), "and retired the guard");
    }

    // ---- Codex #2: the guard keeps saying Retired; a retired guard takes no top-ups ----

    function test_retiredGuard_repeatsRetiredOnEveryCallback_andRefusesFunding() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        vm.prank(user);
        g.withdraw(id);
        vm.recordLogs();
        _check(g); // a clock that missed the first Retired
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], keccak256("Retired(address)"));
        vm.deal(user, 1 ether);
        vm.prank(user);
        vm.expectRevert(GuardFactory.IsRetired.selector);
        factory.fundChecks{value: 0.001 ether}(address(g), _funding(1 hours));
    }

    // ---- Codex #4/#5: REACT a failed delivery brings back; a missed clock announced again ----

    function test_returnedReact_ownerResendsOrTakesIt() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        deal(REACT, address(g), 50 ether); // the bridge returned a failed delivery to its sender, the guard
        vm.prank(stranger);
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.sendToClock{value: 0}(50 ether);
        vm.deal(user, 1 ether);
        vm.prank(user);
        g.sendToClock{value: 0.00002 ether}(20 ether);
        assertEq(bridge.lastRecipient(), g.timer());
        assertEq(bridge.lastAmount(), 20 ether);
        vm.prank(user);
        g.takeReact();
        assertEq(IERC20(REACT).balanceOf(user), 30 ether);
        assertEq(IERC20(REACT).balanceOf(address(g)), 0);
    }

    function test_announce_ownerOnly_onceAnHour_repeatsGuardCreated() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        vm.prank(stranger);
        vm.expectRevert(GuardFactory.NotOwner.selector);
        factory.announce(address(g));
        vm.prank(user);
        vm.expectRevert(GuardFactory.TooSoon.selector);
        factory.announce(address(g));
        _skip(1 days);
        vm.recordLogs();
        vm.prank(user);
        factory.announce(address(g));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(uint256(logs[0].topics[0]), hub.GUARD_CREATED());
        assertEq(address(uint160(uint256(logs[0].topics[2]))), address(g));
        assertEq(address(uint160(uint256(logs[0].topics[3]))), hub.timerAddress(address(g)));
        (uint32 every, bool gone) = abi.decode(logs[0].data, (uint32, bool));
        assertEq(every, 1 hours);
        assertFalse(gone);
        // after the owner withdraws, an announce carries the retirement to the hub (from Base, no Reactive tx)
        uint256 id = g.reviewList(0);
        vm.prank(user);
        g.withdraw(id);
        _skip(1 days);
        vm.recordLogs();
        vm.prank(user);
        factory.announce(address(g));
        logs = vm.getRecordedLogs();
        (, gone) = abi.decode(logs[0].data, (uint32, bool));
        assertTrue(gone);
    }

    // ---- Codex #6: pools the checks can rely on ----

    function test_thinPool_refused() public {
        // a real open holds a small share of CL50 (logged); a pool whose liquidity in range is under
        // MAX_POOL_SHARE times the position's is refused
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        (,,,,,,, uint128 posL,,,,) = INonfungiblePositionManager(NPM).positions(id);
        console2.log("position / pool liquidity, 1e6 = all:", uint256(posL) * 1e6 / ICLPool(CL50).liquidity());
        assertTrue(address(g) != address(0));
        vm.mockCall(CL50, abi.encodeWithSignature("liquidity()"), abi.encode(uint128(posL) * 9));
        (address next,) = factory.nextGuard(stranger);
        deal(WETH, stranger, 0.1e18);
        deal(USDC, stranger, 300e6);
        vm.deal(stranger, 1 ether);
        vm.startPrank(stranger);
        IERC20(WETH).approve(next, 0.1e18);
        IERC20(USDC).approve(next, 300e6);
        GuardCore.OpenParams memory p = _params(0.1e18, 300e6);
        delete p.alternates; // only CL50
        vm.expectRevert(GuardCore.ThinPool.selector);
        factory.openFor{value: CHECK_ETH + SWAP_ETH + 0.0001 ether}(p, _funding(1 hours));
        vm.stopPrank();
    }

    function test_deadGauge_refused() public {
        address gauge = ICLPool(CL50).gauge();
        address voter = ICLGaugeV(gauge).voter();
        vm.mockCall(voter, abi.encodeWithSignature("isActivated(address)", gauge), abi.encode(false));
        (address next,) = factory.nextGuard(user);
        deal(WETH, user, 0.1e18);
        deal(USDC, user, 300e6);
        vm.deal(user, 1 ether);
        vm.startPrank(user);
        IERC20(WETH).approve(next, 0.1e18);
        IERC20(USDC).approve(next, 300e6);
        GuardCore.OpenParams memory p = _params(0.1e18, 300e6);
        delete p.alternates; // only CL50
        vm.expectRevert(GuardCore.DeadGauge.selector);
        factory.openFor{value: CHECK_ETH + SWAP_ETH + 0.0001 ether}(p, _funding(1 hours));
        vm.stopPrank();
    }

    // ---- Codex v2 r2 ----

    function test_ids_twoEqualSendsInOneBlock_differ() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        deal(REACT, address(g), 40 ether);
        vm.deal(user, 1 ether);
        vm.startPrank(user);
        g.sendToClock{value: 0.00002 ether}(20 ether);
        uint256 id1 = bridge.lastId();
        g.sendToClock{value: 0.00002 ether}(20 ether);
        vm.stopPrank();
        assertTrue(bridge.lastId() != id1, "same guard, block, amount, recipient: still a new id");
    }

    function test_occupiedGuard_refusesBeforeMovingAnything() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        // a second NFT of the user's, approved to the guard: refused before the transfer
        (IGuardV2T g2, uint256 id2) = _openFor(user, 0.05e18, 150e6);
        vm.startPrank(user);
        g2.withdraw(id2);
        INonfungiblePositionManager(NPM).approve(address(g), id2);
        vm.expectRevert(GuardCore.Full.selector);
        g.deposit(id2, true, 0);
        vm.stopPrank();
        assertEq(INonfungiblePositionManager(NPM).ownerOf(id2), user, "the NFT never moved");
        assertTrue(id != id2);
    }

    function test_netExitAndAlternates_needAPriceForAero() public {
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        vm.startPrank(user);
        // the route cannot be taken away while moves depend on it
        vm.expectRevert(GuardCore.BadPricePool.selector);
        g.setPricePool(id, address(0));
        g.setAlternates(id, new address[](0));
        g.setPricePool(id, address(0)); // WETH/USDC has no AERO in it
        vm.expectRevert(GuardCore.BadPricePool.selector);
        g.setNetExit(id, 10);
        address[] memory alts = new address[](1);
        alts[0] = CL100;
        vm.expectRevert(GuardCore.BadPricePool.selector);
        g.setAlternates(id, alts);
        vm.stopPrank();
    }

    // ---- Codex v2 r3 ----

    /// Sells WETH into `pool` until its price is at `tick`: a market move of a known size, not a crash to zero.
    function _push(Seller2 s, address pool, int24 tick) internal {
        deal(WETH, address(s), 3_000e18);
        s.sellTo(pool, WETH, true, ISugarHelper(SUGAR).getSqrtRatioAtTick(tick));
    }

    function test_announce_onceADay_neverLockedOut() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        for (uint256 i; i < 12; i++) {
            _skip(1 days);
            vm.prank(user);
            factory.announce(address(g));
        }
        vm.prank(user);
        vm.expectRevert(GuardFactory.TooSoon.selector);
        factory.announce(address(g)); // the same day again
    }

    function test_checkNow_ownerRunsTheCheckFromBase() public {
        (IGuardV2T g,) = _openFor(user, 0.1e18, 300e6);
        vm.expectRevert(GuardCore.NotOwner.selector);
        g.checkNow();
        vm.prank(user);
        g.checkNow();
    }
    /// One pool pushed on its own does not close for good while an alternate at least as deep disagrees.
    function test_priceExit_onePoolPushedAlone_isDeferred() public {
        grace = 0;
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        (, int24 now_,,,,) = ICLPool(CL50).slot0();
        vm.prank(user);
        g.setPriceExit(now_ - 300, now_ + 100_000, true);
        Seller2 s = new Seller2();
        _push(s, CL50, now_ - 500); // CL100 stays where the market is
        // CL100 counts as a reference only if it is at least as deep as CL50
        vm.mockCall(CL100, abi.encodeWithSelector(ICLPool.liquidity.selector), abi.encode(type(uint128).max));
        _skip(31 minutes);
        _check(g);
        _skip(31 minutes);
        vm.recordLogs();
        _check(g);
        (address owner,,,,,,) = g.guarded(id);
        assertEq(owner, user, "kept: a deeper pool of the pair disagrees");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool deferred;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == keccak256("CloseDeferred(uint256,int24,int24)")) deferred = true;
        }
        assertTrue(deferred, "and says so");
    }

    /// A thinner (or dormant) alternate has no say: the exit goes through.
    function test_priceExit_thinnerAlternate_doesNotVeto() public {
        grace = 0;
        (IGuardV2T g, uint256 id) = _openFor(user, 0.1e18, 300e6);
        (, int24 now_,,,,) = ICLPool(CL50).slot0();
        vm.prank(user);
        g.setPriceExit(now_ - 300, now_ + 100_000, true);
        Seller2 s = new Seller2();
        _push(s, CL50, now_ - 500);
        vm.mockCall(CL100, abi.encodeWithSelector(ICLPool.liquidity.selector), abi.encode(uint128(1)));
        _skip(31 minutes);
        _check(g);
        _skip(31 minutes);
        _check(g);
        (address owner,,,,,,) = g.guarded(id);
        assertEq(owner, address(0), "closed: the disagreeing pool is too thin to count");
    }
}
