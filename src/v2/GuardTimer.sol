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
///         On a Cron tick it asks the position's guard on Base for the check (every `checkEvery`) or the daily
///         review. When the guard reports `Retired` (the position left the guard), it stops and sends what is
///         left of its REACT back to the owner on Base through the REACT bridge.
///
///         It has no owner: nobody, including its deployer, can stop it early or take its REACT.
///
///         Deployed once as an implementation by the hub; every timer is an EIP-1167 clone of it (a full copy
///         would not fit in one reaction's gas), set up once by the hub with `initialize`.
contract GuardTimer is AbstractReactive {
    address public constant CRON = 0x0000000000000000000000000000000000fffFfF;
    /// @dev keccak256("Cron1000(uint256)"): about every 13-17 minutes. Every tick is billed to this timer.
    uint256 public constant CRON_TOPIC = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    /// @dev PositionGuard v2: emitted once when its position is gone for good (withdrawn or closed out).
    uint256 public constant RETIRED_TOPIC = uint256(keccak256("Retired(address)"));
    uint32 public constant REVIEW_EVERY = 1 days;
    /// @notice Gas for the callbacks on Base (one position per guard): v1.2 measured check 0.41-0.46M,
    ///         review 0.9M, close with swap 2.0M, move ~2.5M. Billed on gas used, not on this limit.
    uint64 public constant CHECK_GAS = 3_000_000;
    uint64 public constant REVIEW_GAS = 4_000_000;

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

    event Started(uint64 time);
    event CheckRequested(uint64 time);
    event ReviewRequested(uint64 time);
    event Retired(uint256 returned);

    error NotEnough();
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

    /// @notice Set up a clone once, right after the hub deployed it. Starts the clock if the REACT is here.
    function initialize(address guard_, address owner_, uint32 every_) external {
        if (msg.sender != hub) revert NotHub();
        if (initialized) revert Done();
        initialized = true;
        guard = guard_;
        owner = owner_;
        checkEvery = every_;
        // starts now if the REACT is here; if not (or the start fails) the delivery or anyone's start() does it
        try this.start() {} catch {}
    }

    /// @notice Accepts REACT (the bridge delivers the owner's REACT here) and switches the clock on as soon as
    ///         there is enough. Never reverts, so a delivery is never refused.
    receive() external payable override(AbstractPayer, IPayer) {
        if (retired || !initialized) return;
        if (!running) {
            _tryStart();
        } else if (msg.value != 0) {
            // settles a debt run up while the balance was short, so the clock goes on
            try IReserveDeposit(address(SYSTEM)).depositTo{value: msg.value}(address(this)) {} catch {}
        }
    }

    /// @notice Anyone may switch the clock on once the REACT is here (normally the delivery does it).
    function start() external {
        if (retired || running || !initialized) revert Done();
        if (!_tryStart()) revert NotEnough();
    }

    /// @notice Anyone may settle this timer's debt from its own balance.
    function coverDebt() external {
        _coverDebt();
    }

    function _tryStart() internal returns (bool) {
        uint256 need = feePaid ? minStart : minStart + regFee;
        if (address(this).balance < need) return false;
        if (!feePaid) {
            feePaid = true;
            _pay(payable(hub), regFee);
        }
        running = true;
        uint64 now_ = uint64(block.timestamp);
        lastCheck = now_;
        lastReview = now_;
        SYSTEM.subscribe(block.chainid, CRON, CRON_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId, guard, RETIRED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Started(now_);
        return true;
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (retired) return;
        if (log_.chainId == originChainId && log_.contractAddress == guard && log_.topic0 == RETIRED_TOPIC) {
            _retire();
            return;
        }
        if (log_.chainId != block.chainid || log_.contractAddress != CRON || log_.topic0 != CRON_TOPIC) return;
        uint64 now_ = uint64(block.timestamp);
        if (now_ >= lastReview + REVIEW_EVERY) {
            // the review keeps price snapshots too, so it stands in for that period's check
            lastReview = now_;
            lastCheck = now_;
            _callback(REVIEW_GAS, "reviewByReactive(address)");
            emit ReviewRequested(now_);
        } else if (now_ >= lastCheck + checkEvery) {
            lastCheck = now_;
            _callback(CHECK_GAS, "checkByReactive(address)");
            emit CheckRequested(now_);
        }
    }

    /// @dev Stops for good and returns the rest of the REACT to the owner on Base.
    function _retire() internal {
        retired = true;
        running = false;
        SYSTEM.unsubscribe(block.chainid, CRON, CRON_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.unsubscribe(originChainId, guard, RETIRED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        uint256 debt = _SERVICE_PROVIDER.debt(address(this));
        uint256 bal = address(this).balance;
        uint256 back = bal > debt ? bal - debt : 0;
        // this reaction is billed after it runs: keep a margin for it
        back = back > minStart ? back - minStart : 0;
        if (back != 0) {
            try bridge.bridge{value: back}(uint256(keccak256(abi.encode(address(this), block.number))), owner) {}
            catch {
                back = 0;
            }
        }
        emit Retired(back);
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
