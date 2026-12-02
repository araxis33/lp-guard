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
import {ICLPool, IERC20, INonfungiblePositionManager} from "../../src/interfaces/IAero.sol";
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
    function withdrawReserve(uint256 amount) external;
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

    constructor(IERC20 r) {
        react = r;
    }

    function bridge(uint256, address recipient, uint256 amount) external payable {
        require(msg.value >= FEE, "fee");
        react.transferFrom(msg.sender, address(this), amount);
        lastRecipient = recipient;
        lastAmount = amount;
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

    function _params(uint256 weth, uint256 usdc) internal pure returns (GuardCore.OpenParams memory p) {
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
            graceSeconds: 3 hours,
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
        // its own ETH for its own callbacks; its own REACT bridged straight to its own clock
        assertEq(address(g).balance, CHECK_ETH);
        assertEq(bridge.lastRecipient(), g.timer());
        assertEq(bridge.lastAmount(), REACT_OUT);
        // the caller paid check ETH + swap ETH + the bridge fee, the rest came back; the factory holds nothing
        assertEq(user.balance, ethBefore - CHECK_ETH - SWAP_ETH - bridge.FEE());
        assertEq(address(factory).balance, 0);
        assertEq(IERC20(REACT).balanceOf(address(factory)), 0);
        assertEq(IReact(WETH).allowance(user, address(g)), 0, "no allowance left over");
        // GuardCreated carries what the hub needs
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(factory) && uint256(logs[i].topics[0]) == hub.GUARD_CREATED()) {
                assertEq(address(uint160(uint256(logs[i].topics[1]))), user);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), address(g));
                assertEq(address(uint160(uint256(logs[i].topics[3]))), g.timer());
                assertEq(abi.decode(logs[i].data, (uint32)), 1 hours);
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
        vm.expectRevert(GuardCore.NotOwner.selector);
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
        uint256 before = user.balance;
        vm.prank(user);
        g.withdrawReserve(CHECK_ETH);
        assertEq(user.balance, before + CHECK_ETH);
        assertEq(address(g).balance, 0);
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
        deal(WETH, address(s), 3_000e18);
        s.sell(CL50, WETH, true);
        (, int24 low,,,,) = ICLPool(CL50).slot0();
        console2.log("price moved by ticks:", int256(now_) - int256(low));
        _skip(31 minutes); // the 30-minute average follows
        _check(g);
        (address owner,,,,,,) = g.guarded(id);
        assertEq(owner, user, "first sighting only marks it");
        (,,, uint64 seenAt) = g.priceExit();
        assertGt(seenAt, 0);
        uint256 usdcBefore = IERC20(USDC).balanceOf(user);
        _skip(31 minutes);
        uint256 g0 = gasleft();
        _check(g);
        console2.log("gas of the check that closes at the price limit:", g0 - gasleft());
        (owner,,,,,,) = g.guarded(id);
        assertEq(owner, address(0), "closed at the second check");
        assertGt(IERC20(USDC).balanceOf(user), usdcBefore, "paid out in the exit token");
        assertTrue(g.retired(), "and the clock is told to stop");
    }
}
