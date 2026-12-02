// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, console} from "forge-std/Test.sol";
import {GuardTimer, IReactiveBridge} from "../../src/v2/GuardTimer.sol";
import {TimerHub} from "../../src/v2/TimerHub.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// Stands in for Reactive's system contract at 0x8888…: records subscriptions and callback requests.
contract MockSystemV2 {
    uint256 public subs;
    uint256 public unsubs;
    mapping(address => uint256) public debtOf;
    mapping(address => uint256) public deposited;
    ISystemContract.CallbackConfiguration_V_1_0[] internal reqs;

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        subs++;
    }

    bool public failUnsub;

    function setFailUnsub(bool f) external {
        failUnsub = f;
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        require(!failUnsub, "unsub");
        unsubs++;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        reqs.push(cfg);
    }

    function reqCount() external view returns (uint256) {
        return reqs.length;
    }

    function req(uint256 i) external view returns (ISystemContract.CallbackConfiguration_V_1_0 memory) {
        return reqs[i];
    }

    function setDebt(address a, uint256 d) external {
        debtOf[a] = d;
    }

    function debt(address a) external view returns (uint256) {
        return debtOf[a];
    }

    function depositTo(address a) external payable {
        uint256 d = debtOf[a];
        debtOf[a] = d > msg.value ? d - msg.value : 0;
        deposited[a] += msg.value;
    }

    /// Paying the system contract directly settles the payer's debt (AbstractPayer._coverDebt does this).
    receive() external payable {
        uint256 d = debtOf[msg.sender];
        debtOf[msg.sender] = d > msg.value ? d - msg.value : 0;
        paid[msg.sender] += msg.value;
    }

    mapping(address => uint256) public paid;
}

contract MockReactiveBridge is IReactiveBridge {
    address public lastRecipient;
    uint256 public lastAmount;
    address public lastSender;
    uint256 public total;
    bool public paused;

    function setPaused(bool p) external {
        paused = p;
    }

    function bridge(uint256, address recipient) external payable {
        require(!paused, "paused");
        lastRecipient = recipient;
        lastAmount = msg.value;
        lastSender = msg.sender;
        total += msg.value;
    }
}

contract TimerTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant CRON = 0x0000000000000000000000000000000000fffFfF;
    uint256 constant BASE = 8453;
    uint256 constant CRON1000 = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    uint256 constant REG_FEE = 0.5 ether;
    uint256 constant MIN_START = 2 ether;

    address factory = makeAddr("factory");
    address guard = makeAddr("guard");
    address owner = makeAddr("owner");
    MockSystemV2 sys;
    MockReactiveBridge br;
    TimerHub hub;
    uint256 clock = 1_000_000;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystemV2()).code);
        sys = MockSystemV2(payable(SYSTEM));
        br = new MockReactiveBridge();
        vm.chainId(1597);
        hub = new TimerHub(BASE, factory, REG_FEE, MIN_START, br);
        vm.warp(clock);
    }

    function _created(address g, address o, address expected, uint32 every) internal returns (uint256 gasUsed) {
        return _announced(g, o, expected, every, false);
    }

    /// GuardCreated as the factory emits it: on creation (gone = false) or on the owner's announce.
    function _announced(address g, address o, address expected, uint32 every, bool gone)
        internal
        returns (uint256 gasUsed)
    {
        IReactive.LogRecord memory l;
        l.chainId = BASE;
        l.contractAddress = factory;
        l.topic0 = hub.GUARD_CREATED();
        l.topic1 = uint256(uint160(o));
        l.topic2 = uint256(uint160(g));
        l.topic3 = uint256(uint160(expected));
        l.data = abi.encode(every, gone);
        vm.prank(SYSTEM);
        uint256 g0 = gasleft();
        hub.react(l);
        gasUsed = g0 - gasleft();
    }

    function _tick(GuardTimer t) internal {
        IReactive.LogRecord memory l;
        l.chainId = block.chainid;
        l.contractAddress = CRON;
        l.topic0 = CRON1000;
        vm.prank(SYSTEM);
        t.react(l);
    }

    function _retiredLog(GuardTimer t, address from) internal {
        IReactive.LogRecord memory l;
        l.chainId = BASE;
        l.contractAddress = from;
        l.topic0 = t.RETIRED_TOPIC();
        vm.prank(SYSTEM);
        t.react(l);
    }

    function _skip(uint256 dt) internal {
        clock += dt;
        vm.warp(clock);
    }

    function test_reactBeforeDelivery_deploysAtThePredictedAddress_underTheReactiveCap() public {
        address predicted = hub.timerAddress(guard);
        assertEq(predicted.code.length, 0);
        uint256 used = _created(guard, owner, predicted, 1 hours);
        console.log("hub react (clone + initialize, no REACT yet) gas:", used);
        assertLt(used, 900_000);
        assertEq(hub.timerOf(guard), predicted);
        GuardTimer t = GuardTimer(payable(predicted));
        assertEq(t.guard(), guard);
        assertEq(t.owner(), owner);
        assertEq(t.checkEvery(), 1 hours);
        assertFalse(t.running());
        // the REACT arrives later through the bridge: the delivery starts the clock and pays the hub
        uint256 subsBefore = sys.subs();
        vm.deal(address(this), 10 ether);
        (bool ok,) = predicted.call{value: 10 ether}("");
        assertTrue(ok);
        assertTrue(t.running());
        assertEq(sys.subs(), subsBefore + 1); // Cron (the guard's Retired was subscribed at setup)
        assertEq(predicted.balance, 10 ether - REG_FEE);
        assertEq(address(hub).balance, REG_FEE); // the fee stays on the hub's own balance
        assertEq(sys.deposited(predicted), 0, "nothing of the owner's REACT went into system reserves");
    }

    function test_reactAfterDelivery_startsAtOnce_andGasStaysUnderTheCap() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether); // the bridge delivered to the code-less address first
        uint256 used = _created(guard, owner, predicted, 2 hours);
        console.log("hub react (clone + initialize + start + fee) gas:", used);
        assertLt(used, 900_000);
        GuardTimer t = GuardTimer(payable(predicted));
        assertTrue(t.running());
        assertTrue(t.feePaid());
        assertEq(predicted.balance, 10 ether - REG_FEE);
    }

    function test_tooLittleReact_doesNotStart_untilTopUp() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, MIN_START); // short of minStart + fee
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        assertFalse(t.running());
        t.poke(); // not enough yet: does nothing
        assertFalse(t.running());
        vm.deal(address(this), 1 ether);
        (bool ok,) = predicted.call{value: 1 ether}("");
        assertTrue(ok);
        assertTrue(t.running());
    }

    function test_duplicateOrForeignLogs_deployNothing() public {
        address predicted = hub.timerAddress(guard);
        _created(guard, owner, predicted, 1 hours);
        _created(guard, makeAddr("attacker"), predicted, 1 minutes); // same guard again
        assertEq(hub.timerCount(), 1);
        assertEq(GuardTimer(payable(predicted)).owner(), owner);
        // a GuardCreated from any contract but the factory
        IReactive.LogRecord memory l;
        l.chainId = BASE;
        l.contractAddress = makeAddr("fakeFactory");
        l.topic0 = hub.GUARD_CREATED();
        l.topic2 = uint256(uint160(makeAddr("g2")));
        l.data = abi.encode(uint32(1 hours), false);
        vm.prank(SYSTEM);
        hub.react(l);
        assertEq(hub.timerCount(), 1);
        // only the system may call react
        vm.expectRevert();
        hub.react(l);
    }

    function test_onlyTheHubInitializes_andTheImplementationIsInert() public {
        address predicted = hub.timerAddress(guard);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        vm.expectRevert(GuardTimer.NotHub.selector);
        t.initialize(makeAddr("x"), makeAddr("y"), 1, false);
        vm.prank(address(hub));
        vm.expectRevert(GuardTimer.Done.selector);
        t.initialize(makeAddr("x"), makeAddr("y"), 1, false);
        GuardTimer impl = GuardTimer(payable(hub.implementation()));
        vm.deal(address(impl), 1 ether);
        impl.poke(); // the implementation never sends anything anywhere
        assertEq(address(impl).balance, 1 ether);
        assertEq(br.total(), 0);
    }

    function test_clock_reviewDaily_checksAtTheOwnersPace() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 2 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        uint256 n0 = sys.reqCount();
        _skip(1 hours);
        _tick(t);
        assertEq(sys.reqCount(), n0); // not yet: every 2 hours
        _skip(1 hours);
        _tick(t);
        assertEq(sys.reqCount(), n0 + 1);
        ISystemContract.CallbackConfiguration_V_1_0 memory r = sys.req(n0);
        assertEq(r.recipient, guard);
        assertEq(r.chainId, BASE);
        assertEq(r.payload, abi.encodeWithSignature("checkByReactive(address)", address(0)));
        _skip(22 hours);
        uint256 n1 = sys.reqCount();
        _tick(t);
        // a review day asks for the review AND the check, each with its own gas
        assertEq(sys.reqCount(), n1 + 2);
        r = sys.req(n1); // protection first
        assertEq(r.payload, abi.encodeWithSignature("checkByReactive(address)", address(0)));
        assertEq(r.gasLimit, t.CHECK_GAS());
        r = sys.req(n1 + 1);
        assertEq(r.payload, abi.encodeWithSignature("reviewByReactive(address)", address(0)));
        assertEq(r.gasLimit, t.REVIEW_GAS());
    }

    function test_retired_stopsAndReturnsTheRestToTheOwnerOnBase() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        _retiredLog(t, makeAddr("notTheGuard")); // ignored
        assertTrue(t.running());
        sys.setDebt(predicted, 0.25 ether);
        uint256 unsubs = sys.unsubs();
        _retiredLog(t, guard);
        assertTrue(t.retired());
        assertFalse(t.running());
        assertEq(sys.unsubs(), unsubs + 2);
        assertEq(br.lastRecipient(), owner);
        assertEq(br.lastSender(), predicted);
        // balance minus debt minus the margin kept for this reaction's own bill
        assertEq(br.lastAmount(), 10 ether - REG_FEE - 0.25 ether - t.LAST_BILL());
        // no more callbacks after retiring
        uint256 n = sys.reqCount();
        _skip(2 days);
        _tick(t);
        assertEq(sys.reqCount(), n);
    }

    // ---- Codex v2 r1: #2 retirement never missed, #3 REACT always refundable, #4 delivery never refused ----

    function test_retiredBeforeAnyReact_theLateDeliveryGoesStraightHome() public {
        address predicted = hub.timerAddress(guard);
        _created(guard, owner, predicted, 1 hours); // no REACT yet
        GuardTimer t = GuardTimer(payable(predicted));
        _retiredLog(t, guard); // heard: subscribed at setup, before any REACT
        assertTrue(t.retired());
        sys.setDebt(predicted, 0.01 ether); // that reaction was billed to an empty timer
        vm.deal(address(this), 5 ether);
        (bool ok,) = predicted.call{value: 5 ether}("");
        assertTrue(ok);
        assertFalse(t.running(), "never started for an empty guard");
        assertEq(sys.debt(predicted), 0, "the debt is settled first");
        assertEq(br.lastRecipient(), owner);
        assertEq(br.lastAmount(), 5 ether - 0.01 ether, "everything else goes home, no fee to the hub");
        assertEq(address(hub).balance, 0);
    }

    function test_runningTopUp_paysOnlyTheDebt_restStaysRefundable() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        sys.setDebt(predicted, 0.3 ether); // ran dry for a while
        vm.deal(address(this), 2 ether);
        (bool ok,) = predicted.call{value: 2 ether}("");
        assertTrue(ok);
        assertEq(sys.debt(predicted), 0);
        assertEq(sys.paid(predicted), 0.3 ether, "exactly the debt");
        assertEq(sys.deposited(predicted), 0, "nothing parked in reserves it could never leave");
        assertEq(predicted.balance, 10 ether - REG_FEE + 2 ether - 0.3 ether);
        // at retirement all of it but the last bill goes home
        _retiredLog(t, guard);
        assertEq(br.lastAmount(), 10 ether - REG_FEE + 2 ether - 0.3 ether - t.LAST_BILL());
    }

    function test_refund_isRepeatable_lateArrivalsAndLeftoversGoHome() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        br.setPaused(true); // the bridge refuses at retirement
        _retiredLog(t, guard);
        assertTrue(t.retired());
        assertEq(br.total(), 0);
        assertEq(predicted.balance, 10 ether - REG_FEE, "kept, not lost");
        br.setPaused(false);
        t.poke(); // anyone, later
        assertEq(br.total(), 10 ether - REG_FEE, "all of it: no reaction bill to keep back outside a reaction");
        // a top-up that was in flight arrives after retirement: straight home
        vm.deal(address(this), 3 ether);
        (bool ok,) = predicted.call{value: 3 ether}("");
        assertTrue(ok);
        assertEq(br.total(), 13 ether - REG_FEE);
        assertEq(predicted.balance, 0);
        // a second Retired (the guard repeats it) changes nothing
        uint256 unsubs = sys.unsubs();
        _retiredLog(t, guard);
        assertEq(sys.unsubs(), unsubs);
    }

    function test_delivery_neverReverts_evenWithLittleGas() public {
        address predicted = hub.timerAddress(guard);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        vm.deal(address(this), 10 ether);
        (bool ok,) = predicted.call{value: 10 ether, gas: 50_000}("");
        assertTrue(ok, "accepted");
        assertFalse(t.running(), "too little gas to start: kept for later");
        t.poke();
        assertTrue(t.running());
    }

    function test_hub_mismatchDeploysNothing_andFeeSettlesItsDebt() public {
        address wrong = makeAddr("wrongTimer");
        _created(guard, owner, wrong, 1 hours);
        assertEq(hub.timerOf(guard), address(0));
        assertEq(hub.timerAddress(guard).code.length, 0);
        // a later, correct announcement deploys it
        _created(guard, owner, hub.timerAddress(guard), 1 hours);
        assertEq(hub.timerOf(guard), hub.timerAddress(guard));
        // the hub ran into debt: the next fee settles it, the rest stays on its balance
        sys.setDebt(address(hub), 0.2 ether);
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(hub).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(sys.debt(address(hub)), 0);
        assertEq(address(hub).balance, 0.8 ether);
    }

    // ---- Codex v2 r2: the owner reaches the clock from Base; message ids never repeat ----

    function test_announceOfARetiredGuard_withNoClockYet_deploysItStopped_andSendsTheReactHome() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 7 ether); // REACT delivered, but the hub missed the creation, then the owner withdrew
        uint256 used = _announced(guard, owner, predicted, 1 hours, true);
        console.log("hub react (deploy stopped + send home) gas:", used);
        assertLt(used, 900_000);
        GuardTimer t = GuardTimer(payable(predicted));
        assertTrue(t.retired());
        assertFalse(t.running());
        assertEq(br.lastRecipient(), owner);
        assertEq(br.total(), 7 ether, "all of it home, no fee to the hub");
    }

    function test_announceOfARetiredGuard_stopsAClockThatMissedRetired() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        assertTrue(t.running());
        uint256 used = _announced(guard, owner, predicted, 1 hours, true);
        console.log("hub react (stop existing clock + send home) gas:", used);
        assertLt(used, 900_000);
        assertTrue(t.retired());
        assertFalse(t.running());
        assertEq(br.total(), 10 ether - REG_FEE, "in the hub's reaction: nothing kept back for a bill");
        // no more checks
        uint256 n = sys.reqCount();
        _skip(1 days);
        _tick(t);
        assertEq(sys.reqCount(), n);
    }

    function test_announceOfAnActiveGuard_wakesAnIdleClock() public {
        address predicted = hub.timerAddress(guard);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        // a delivery that came with too little gas to start it
        vm.deal(address(this), 10 ether);
        (bool ok,) = predicted.call{value: 10 ether, gas: 50_000}("");
        assertTrue(ok);
        assertFalse(t.running());
        _announced(guard, owner, predicted, 1 hours, false);
        assertTrue(t.running(), "the owner's announce from Base started it");
        assertEq(hub.timerCount(), 1, "nothing deployed twice");
    }

    function test_sendHome_everyMessageHasItsOwnId() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        _retiredLog(t, guard);
        assertEq(t.sent(), 1);
        vm.deal(address(this), 1 ether);
        (bool ok,) = predicted.call{value: 1 ether}(""); // same block
        assertTrue(ok);
        assertEq(t.sent(), 2, "a second message in the same block gets a new id");
    }

    // ---- Codex v2 r4: a cleanup that failed is tried again ----

    function test_failedUnsubscribe_isRetriedByTheNextTick() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        assertTrue(t.subCron() && t.subRetired());
        sys.setFailUnsub(true);
        _retiredLog(t, guard);
        assertTrue(t.retired(), "the stop holds although cleanup failed");
        assertTrue(t.subCron() && t.subRetired(), "both still marked");
        uint256 n = sys.reqCount();
        sys.setFailUnsub(false);
        _skip(2 hours);
        _tick(t); // a tick that still arrives
        assertEq(sys.reqCount(), n, "no callback from a stopped clock");
        assertFalse(t.subCron() || t.subRetired(), "cleanup done on the retry");
    }

    function test_repeatedRetired_retriesTheCleanup() public {
        address predicted = hub.timerAddress(guard);
        vm.deal(predicted, 10 ether);
        _created(guard, owner, predicted, 1 hours);
        GuardTimer t = GuardTimer(payable(predicted));
        sys.setFailUnsub(true);
        _retiredLog(t, guard);
        assertTrue(t.subRetired());
        sys.setFailUnsub(false);
        _retiredLog(t, guard); // the guard repeats Retired on a later callback
        assertFalse(t.subCron() || t.subRetired(), "the repeat cleaned up");
    }
}
