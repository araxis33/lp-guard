// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";

/// @dev Reactive system contract: credits a reactive contract's reserves (clears its debt first).
interface IReserveDeposit {
    function depositTo(address reactiveContract) external payable;
}

/// @dev Reactive Network side of the REACT bridge (Base route): native REACT in, wrapped REACT out on Base.
interface IReactiveBridge {
    function bridge(uint256 uniqueish, address recipient) external payable;
}

/// @title GuardTimer
/// @notice The clock of ONE guarded position, on Reactive Network. Deployed by the TimerHub with CREATE2 at an
///         address the factory on Base knows in advance, so the owner's REACT is bridged straight to it before
///         or after it exists. It spends only that REACT: nobody else's position is paid from it.
///
///         On a Cron tick it asks the position's guard on Base for the check (every `checkEvery`) and, once a
///         day, for the review as well. When the guard reports `Retired` (the position left the guard), it stops
///         and sends what is left of its REACT back to the owner on Base through the REACT bridge.
///
///         The REACT stays on the timer's own balance (Reactive bills a reaction from it); only an actual debt is
///         ever paid to the system contract, so whatever is not spent can always be sent back.
///
///         It has no owner: nobody, including its deployer, can stop it early or take its REACT. Anyone may
///         `poke` it: settle its debt from its own balance, start it once funded, or send the rest back once retired.
///
///         Deployed once as an implementation by the hub; every timer is an EIP-1167 clone of it (a full copy
///         would not fit in one reaction's gas), set up once by the hub with `initialize`.
contract GuardTimer is AbstractReactive {
    address public constant CRON = 0x0000000000000000000000000000000000fffFfF;
    /// @dev keccak256("Cron1000(uint256)"): about every 13-17 minutes. Every tick is billed to this timer.
    uint256 public constant CRON_TOPIC = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    /// @dev PositionGuard v2: emitted when its position is gone for good, and again on every callback after that.
    uint256 public constant RETIRED_TOPIC = uint256(keccak256("Retired(address)"));
    uint32 public constant REVIEW_EVERY = 1 days;
    /// @notice Gas for the callbacks on Base (one position per guard): v1.2 measured check 0.41-0.46M,
    ///         review 0.9M, close with swap 2.0M, move ~2.5M. Billed on gas used, not on this limit.
    uint64 public constant CHECK_GAS = 3_000_000;
    uint64 public constant REVIEW_GAS = 4_000_000;
    /// @notice Kept back when the retiring reaction sends the REACT home: that reaction is billed after it runs.
    ///         Whatever of it is not billed goes home at the next `poke` (anyone, or the next REACT that arrives).
    uint256 public constant LAST_BILL = 0.1 ether;
    /// @notice Gas a delivery gives `poke` from `receive`; with less, the REACT is just kept (anyone pokes later).
    uint256 public constant POKE_GAS = 400_000;

    uint256 public immutable originChainId;
    address public immutable hub;
    uint256 public immutable regFee; // REACT paid back to the hub for deploying this timer
    uint256 public immutable minStart; // least REACT on hand to switch the clock on
    IReactiveBridge public immutable bridge;

    address public guard; // PositionGuard clone on Base
    address public owner; // gets the leftover REACT on Base
    uint32 public checkEvery;
    bool public initialized;
    bool public running;
    bool public retired;
    bool public feePaid;
    uint64 public lastCheck;
    uint64 public lastReview;
    uint256 public sent; // REACT bridge messages sent home: each gets its own id
    bool public subRetired; // still subscribed to the guard's Retired
    bool public subCron; // still subscribed to the Cron ticks

    event Started(uint64 time);
    event CheckRequested(uint64 time);
    event ReviewRequested(uint64 time);
    event Retired();
    event Returned(uint256 amount);

    error Done();
    error NotHub();

    /// @dev The implementation: deployed by the hub, never used as a clock itself.
    constructor(uint256 originChainId_, uint256 regFee_, uint256 minStart_, IReactiveBridge bridge_) {
        originChainId = originChainId_;
        hub = msg.sender;
        regFee = regFee_;
        minStart = minStart_;
        bridge = bridge_;
        initialized = true;
        retired = true;
    }

    /// @notice Set up a clone once, right after the hub deployed it. Listens for the guard's `Retired` from now on
    ///         (even before any REACT is here), and starts the clock if the REACT already arrived.
    function initialize(address guard_, address owner_, uint32 every_, bool retired_) external {
        if (msg.sender != hub) revert NotHub();
        if (initialized) revert Done();
        initialized = true;
        guard = guard_;
        owner = owner_;
        checkEvery = every_;
        if (retired_) {
            // deployed late for a guard that already retired (its owner's announce): never starts
            retired = true;
            emit Retired();
        } else {
            SYSTEM.subscribe(originChainId, guard_, RETIRED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            subRetired = true;
        }
        // a start or return that fails here is retried by the next delivery, anyone's poke or an announce
        try this.poke{gas: POKE_GAS}() {} catch {}
    }

    /// @notice The hub, on the owner's announce of a retired guard (read on Base): stop, and send the REACT home.
    ///         Runs in the hub's reaction, so nothing is kept back for a bill of this timer's own.
    function hubRetire() external {
        if (msg.sender != hub) revert NotHub();
        if (!retired) _retire(0);
        else try this.poke{gas: POKE_GAS}() {} catch {}
    }

    /// @dev Called by the timer on itself, one subscription at a time with its own gas: each that fails stays
    ///      marked and is tried again by the next tick, poke or announce (Codex v2 r4).
    function unsubscribeOne(bool cron) external {
        if (msg.sender != address(this)) revert NotHub();
        if (cron) {
            SYSTEM.unsubscribe(block.chainid, CRON, CRON_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            subCron = false;
        } else {
            SYSTEM.unsubscribe(originChainId, guard, RETIRED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            subRetired = false;
        }
    }

    /// @dev Retired: drops whatever subscription is still left.
    function _cleanup() internal {
        if (subRetired) try this.unsubscribeOne{gas: 100_000}(false) {} catch {}
        if (subCron) try this.unsubscribeOne{gas: 100_000}(true) {} catch {}
    }

    /// @notice Accepts REACT (the bridge delivers the owner's REACT here) and never reverts, so a delivery is never
    ///         refused: the only thing it does is a gas-capped `poke`, whose failure is ignored.
    receive() external payable override(AbstractPayer, IPayer) {
        if (gasleft() > POKE_GAS + 20_000) {
            try this.poke{gas: POKE_GAS}() {} catch {}
        }
    }

    /// @notice Anyone, any time, as often as they like: pays this timer's debt from its own balance (so its
    ///         reactions run again), then switches the clock on if enough REACT is here, or, once retired, sends
    ///         everything left to the owner on Base. Does nothing it cannot do yet.
    function poke() external {
        // the implementation (no guard, no owner) and a clone not yet set up do nothing
        if (!initialized || guard == address(0)) return;
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        if (debt != 0) {
            if (address(this).balance < debt) return;
            _pay(payable(address(_SERVICE_PROVIDER)), debt);
        }
        if (retired) {
            _cleanup();
            _sendHome(0);
        } else if (!running) {
            _tryStart();
        }
    }

    function _tryStart() internal {
        uint256 need = feePaid ? minStart : minStart + regFee;
        if (address(this).balance < need) return;
        if (!feePaid) {
            feePaid = true;
            _pay(payable(hub), regFee);
        }
        running = true;
        uint64 now_ = uint64(block.timestamp);
        lastCheck = now_;
        lastReview = now_;
        SYSTEM.subscribe(block.chainid, CRON, CRON_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        subCron = true;
        emit Started(now_);
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (log_.chainId == originChainId && log_.contractAddress == guard && log_.topic0 == RETIRED_TOPIC) {
            if (!retired) _retire(LAST_BILL);
            else _cleanup(); // a Retired that still arrives: its unsubscribe failed before
            return;
        }
        if (retired) {
            // a tick that still reaches a stopped clock: its cleanup failed before, try again
            _cleanup();
            return;
        }
        if (!running) return;
        if (log_.chainId != block.chainid || log_.contractAddress != CRON || log_.topic0 != CRON_TOPIC) return;
        uint64 now_ = uint64(block.timestamp);
        // separate callbacks with their own gas: a review day still checks, and the check is asked for first
        if (now_ >= lastCheck + checkEvery) {
            lastCheck = now_;
            _callback(CHECK_GAS, "checkByReactive(address)");
            emit CheckRequested(now_);
        }
        if (now_ >= lastReview + REVIEW_EVERY) {
            lastReview = now_;
            _callback(REVIEW_GAS, "reviewByReactive(address)");
            emit ReviewRequested(now_);
        }
    }

    /// @dev Stops for good and sends the REACT home, keeping `keep` for the bill of the reaction this runs in.
    function _retire(uint256 keep) internal {
        // the stop itself: committed whatever happens to the steps after it
        retired = true;
        running = false;
        emit Retired();
        // the return home first, with its gas set aside; cleanup takes what is left and is retried if it falls short
        if (gasleft() > POKE_GAS + 20_000) {
            try this.sendHomeKeeping{gas: POKE_GAS}(keep) {} catch {}
        }
        _cleanup();
    }

    /// @dev Called by the timer on itself from `_retire`: the return home, with its own gas.
    function sendHomeKeeping(uint256 keep) external {
        if (msg.sender != address(this)) revert NotHub();
        _sendHome(keep);
    }

    /// @dev Bridges everything above the debt and `keep` to the owner on Base. A bridge that refuses (too little
    ///      to cover its fee, bridging paused) leaves the REACT here for the next `poke`.
    function _sendHome(uint256 keep) internal {
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        uint256 bal = address(this).balance;
        if (bal <= debt + keep) return;
        uint256 back = bal - debt - keep;
        try bridge.bridge{value: back}(uint256(keccak256(abi.encode(address(this), ++sent))), owner) {
            emit Returned(back);
        } catch {}
    }

    function _callback(uint64 gas, string memory sig) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: originChainId,
                recipient: guard,
                gasLimit: gas,
                payload: abi.encodeWithSignature(sig, address(0))
            })
        );
    }
}
