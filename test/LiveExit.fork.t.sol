// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {GuardCore} from "../src/GuardCore.sol";
import {GuardReactive} from "../src/GuardReactive.sol";
import {ISubscriptionService} from "@reactive/src/interfaces/ISubscriptionService.sol";

interface IBal {
    function balanceOf(address) external view returns (uint256);
}

interface ILiveGuard {
    function takeParked(uint256 id) external;
}

/// The way out, on the contracts that are live (forks; nothing is sent to either network):
/// - Base: the owner takes the parked coins of position 5069066 back from the live guard; a stranger cannot;
///   after that there is nothing left to take.
/// - Reactive: the deployer stops the clock and takes REACT back from the live GuardReactive; a stranger cannot.
/// Base runs on the last block before the re-entry of 1 Dec (LIVE_BLOCK overrides); Reactive on the latest
/// block as a live check (REACT_BLOCK pins it).
contract LiveExitTest is Test {
    address constant GUARD = 0x6D8515f34F020b5D274B5B08b2322Ae41E0b5E85;
    address constant RX = 0xAC3987961BD8e05b707D984023014Af6F4260bac;
    address constant OWNER = 0x2ab08a231389fD6c1cb368769aE5Ba3f999209e4;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant ID = 5069066;
    bytes32 constant UNPARKED = keccak256("Unparked(uint256,address,uint256,uint256)");

    address stranger = makeAddr("stranger");

    function _base() internal {
        string memory rpc = vm.envOr("BASE_RPC", string("https://base-rpc.publicnode.com"));
        // the coins were parked until 1 Dec 22:25 UTC, when the guard put them back into CL50 by itself
        // (Reentered 5069066 -> 6003342, tx 0x60cbe002…f7e7, block 64867826): the last block with them parked
        uint256 b = vm.envOr("LIVE_BLOCK", uint256(64_867_825));
        vm.createSelectFork(rpc, b);
    }

    function _reactive() internal {
        string memory rpc = vm.envOr("REACT_RPC", string("https://mainnet-rpc.rnk.dev/"));
        uint256 b = vm.envOr("REACT_BLOCK", uint256(0));
        if (b == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, b);
    }

    function test_live_ownerTakesParkedCoins_strangerCannot() public {
        _base();
        vm.prank(stranger);
        vm.expectRevert(GuardCore.NotOwner.selector);
        ILiveGuard(GUARD).takeParked(ID);

        uint256 u0 = IBal(USDC).balanceOf(OWNER);
        uint256 w0 = IBal(WETH).balanceOf(OWNER);
        uint256 gu0 = IBal(USDC).balanceOf(GUARD);
        uint256 gw0 = IBal(WETH).balanceOf(GUARD);
        vm.recordLogs();
        vm.prank(OWNER);
        ILiveGuard(GUARD).takeParked(ID);

        // the exact parked amounts, from the guard's own Unparked event (pool WETH/USDC: token0 WETH, token1 USDC)
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 a0;
        uint256 a1;
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == GUARD && logs[i].topics[0] == UNPARKED) {
                assertEq(uint256(logs[i].topics[1]), ID, "event for this plan");
                assertEq(address(uint160(uint256(logs[i].topics[2]))), OWNER, "event names the owner");
                (a0, a1) = abi.decode(logs[i].data, (uint256, uint256));
                seen = true;
            }
        }
        assertTrue(seen, "Unparked emitted");
        assertGt(a0 + a1, 0, "something was parked");
        assertGt(a1, 9_000_000, "about 9.72 USDC parked");
        assertEq(IBal(WETH).balanceOf(OWNER) - w0, a0, "owner got exactly the parked WETH");
        assertEq(IBal(USDC).balanceOf(OWNER) - u0, a1, "owner got exactly the parked USDC");
        assertEq(gw0 - IBal(WETH).balanceOf(GUARD), a0, "the WETH left the guard");
        assertEq(gu0 - IBal(USDC).balanceOf(GUARD), a1, "the USDC left the guard");

        // the record is cleared: a second take moves nothing (owner is zero now, so it reverts) and balances stay
        vm.prank(OWNER);
        vm.expectRevert(GuardCore.NotOwner.selector);
        ILiveGuard(GUARD).takeParked(ID); // nothing left: the plan is gone
        assertEq(IBal(USDC).balanceOf(OWNER) - u0, a1, "no second payout");
    }

    function test_live_deployerStopsClock_andTakesReactBack_strangerCannot() public {
        _reactive();
        GuardReactive rx = GuardReactive(payable(RX));
        address dep = rx.deployer();
        assertGt(rx.cronTopic(), 0, "clock is on");

        vm.startPrank(stranger);
        vm.expectRevert(GuardReactive.NotDeployer.selector);
        rx.stop();
        vm.expectRevert(GuardReactive.NotDeployer.selector);
        rx.withdraw(payable(stranger), 1);
        vm.stopPrank();

        uint256 topic = rx.cronTopic();
        // the subscription itself is removed at the Reactive system contract, not just a local flag
        vm.expectCall(SYSTEM, abi.encodeWithSelector(ISubscriptionService.unsubscribe.selector, block.chainid, rx.CRON(), topic));
        vm.prank(dep);
        rx.stop();
        assertEq(rx.cronTopic(), 0, "clock is off");

        address payable to = payable(makeAddr("back"));
        uint256 amount = address(rx).balance / 2;
        assertGt(amount, 1 ether, "there is REACT to take back");
        uint256 b0 = to.balance;
        vm.prank(dep);
        rx.withdraw(to, amount);
        assertEq(to.balance - b0, amount, "REACT came back");
    }
}
