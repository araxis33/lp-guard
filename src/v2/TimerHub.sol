// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {GuardTimer, IReactiveBridge} from "./GuardTimer.sol";

/// @title TimerHub
/// @notice Puts a GuardTimer in place for every guard the GuardFactory on Base makes, and does nothing else.
///         It hears only that factory's `GuardCreated` and deploys the timer as an EIP-1167 clone with CREATE2
///         (salt = the guard), so the address is known on Base before the timer exists and the owner's REACT
///         is bridged straight to it. Each timer pays back `regFee` for its own deployment from that REACT.
///
///         It pays for each deployment before the timer repays it, so it starts with a stock of REACT. If it
///         runs dry it stops hearing GuardCreated until a fee or a top-up settles its debt; a guard whose clock
///         was missed meanwhile is announced again by its owner (GuardFactory.announce), and deployed then.
///
///         It has no owner: nobody, including its deployer, can stop it, change it or take its REACT.
///         Anyone can keep it alive by sending REACT (receive) or calling coverDebt().
contract TimerHub is AbstractReactive {
    /// @dev Factory: GuardCreated(owner indexed, guard indexed, timer indexed, checkEvery)
    uint256 public constant GUARD_CREATED =
        uint256(keccak256("GuardCreated(address,address,address,uint32,bool)"));

    /// @dev The same budget the timer gives `poke` on a delivery.
    uint256 internal constant POKE_GAS = 400_000;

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

    /// @notice Accepts REACT from anyone (timers pay their fee here); it stays on the hub's balance, from which
    ///         Reactive bills its reactions. Settles a debt with it when there is one, so the hub hears again.
    receive() external payable override(AbstractPayer, IPayer) {
        if (gasleft() > 60_000) {
            try this.coverDebt{gas: 50_000}() {} catch {}
        }
    }

    /// @notice Anyone may settle the hub's debt from its own balance (does nothing when it owes nothing or cannot).
    function coverDebt() external {
        uint256 d = _SERVICE_PROVIDER.debt(address(this));
        if (d != 0 && address(this).balance >= d) _pay(payable(address(_SERVICE_PROVIDER)), d);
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
        if (guard == address(0)) return;
        (uint32 every, bool gone) = abi.decode(log_.data, (uint32, bool));
        address known = timerOf[guard];
        if (known != address(0)) {
            // the owner's announce from Base: wake the clock, or stop it if the guard retired (never reverts)
            if (gone) try GuardTimer(payable(known)).hubRetire() {} catch {}
            else try GuardTimer(payable(known)).poke{gas: POKE_GAS}() {} catch {}
            return;
        }
        // the factory and this hub must agree on where the clock is, or the owner's REACT went elsewhere: deploy
        // nothing (the deployment scripts check both sides agree before the factory takes any funds)
        if (timerAddress(guard) != expected) {
            emit TimerMismatch(guard, expected, timerAddress(guard));
            return;
        }
        bytes memory code = _cloneCode(implementation);
        address t;
        assembly ("memory-safe") {
            t := create2(0, add(code, 0x20), mload(code), guard)
        }
        // nothing deployed (out of gas): nothing recorded, so the owner's `announce` deploys it later
        if (t == address(0)) return;
        timerOf[guard] = t;
        ++timerCount;
        emit TimerDeployed(guard, t, owner_, every);
        // starts the clock at once if the owner's REACT has already arrived; a retired guard's clock starts
        // stopped and sends home whatever already waited for it
        GuardTimer(payable(t)).initialize(guard, owner_, every, gone); // never reverts on a missing balance
    }
}
