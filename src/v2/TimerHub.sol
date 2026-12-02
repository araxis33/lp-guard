// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {GuardTimer, IReactiveBridge, IReserveDeposit} from "./GuardTimer.sol";

/// @title TimerHub
/// @notice Puts a GuardTimer in place for every guard the GuardFactory on Base makes, and does nothing else.
///         It hears only that factory's `GuardCreated` and deploys the timer as an EIP-1167 clone with CREATE2
///         (salt = the guard), so the address is known on Base before the timer exists and the owner's REACT
///         is bridged straight to it. Each timer pays back `regFee` for its own deployment from that REACT.
///
///         It has no owner: nobody, including its deployer, can stop it, change it or take its REACT.
///         Anyone can keep it alive by sending REACT (receive) or calling coverDebt().
contract TimerHub is AbstractReactive {
    /// @dev Factory: GuardCreated(owner indexed, guard indexed, timer indexed, checkEvery)
    uint256 public constant GUARD_CREATED = uint256(keccak256("GuardCreated(address,address,address,uint32)"));

    uint256 public immutable originChainId; // Base
    address public immutable factory; // GuardFactory on Base
    /// @notice The timer every clone runs (deployed by this hub in its constructor).
    address public immutable implementation;

    mapping(address guard => address) public timerOf;
    uint256 public timerCount;

    event TimerDeployed(address indexed guard, address indexed timer, address indexed owner, uint32 checkEvery);
    event TimerMismatch(address indexed guard, address expected, address deployed);

    error BadConfig();

    constructor(uint256 originChainId_, address factory_, uint256 regFee_, uint256 minStart_, IReactiveBridge bridge_)
        payable
    {
        if (factory_ == address(0) || address(bridge_) == address(0)) revert BadConfig();
        originChainId = originChainId_;
        factory = factory_;
        implementation = address(new GuardTimer(originChainId_, regFee_, minStart_, bridge_));
        SYSTEM.subscribe(originChainId_, factory_, GUARD_CREATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Accepts REACT from anyone (timers pay their fee here) and tries to settle debt with it.
    receive() external payable override(AbstractPayer, IPayer) {
        if (msg.value != 0) {
            try IReserveDeposit(address(SYSTEM)).depositTo{value: msg.value}(address(this)) {} catch {}
        }
    }

    function coverDebt() external {
        _coverDebt();
    }

    /// @notice keccak256 of the clone creation code: the factory on Base computes timer addresses with it.
    function timerCodeHash() public view returns (bytes32) {
        return keccak256(_cloneCode(implementation));
    }

    /// @notice Where the timer of `guard` is (or will be).
    function timerAddress(address guard) public view returns (address) {
        return address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(bytes1(0xff), address(this), bytes32(uint256(uint160(guard))), timerCodeHash())
                    )
                )
            )
        );
    }

    /// @dev EIP-1167 minimal proxy creation code for `impl`.
    function _cloneCode(address impl) internal pure returns (bytes memory) {
        return abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3"
        );
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (log_.chainId != originChainId || log_.contractAddress != factory || log_.topic0 != GUARD_CREATED) return;
        address owner_ = address(uint160(log_.topic1));
        address guard = address(uint160(log_.topic2));
        address expected = address(uint160(log_.topic3));
        // a log delivered twice, or a guard seen before, deploys nothing
        if (guard == address(0) || timerOf[guard] != address(0)) return;
        uint32 every = abi.decode(log_.data, (uint32));
        bytes memory code = _cloneCode(implementation);
        address t;
        assembly ("memory-safe") {
            t := create2(0, add(code, 0x20), mload(code), guard)
        }
        if (t == address(0)) return; // nothing deployed: the guard has no clock, its owner can take the position back
        timerOf[guard] = t;
        ++timerCount;
        if (t != expected) emit TimerMismatch(guard, expected, t);
        emit TimerDeployed(guard, t, owner_, every);
        // starts the clock at once if the owner's REACT has already arrived
        GuardTimer(payable(t)).initialize(guard, owner_, every); // never reverts on a missing balance
    }
}
