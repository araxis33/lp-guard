// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {GuardCore} from "../GuardCore.sol";

/// @dev The REACT ERC20 on Base (only what the factory uses).
interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @dev Reactive Bridge on Base (REACT ERC20 -> native REACT on Reactive Network).
interface IReactBridge {
    function bridge(uint256 uniqueish, address recipient, uint256 amount) external payable;
}

/// @dev What the factory calls on a fresh guard (owner functions run in the guard's modules via its fallback).
interface IGuardV2 {
    function initialize(address user, address timer) external;
    function open(GuardCore.OpenParams calldata p) external payable returns (uint256 tokenId);
    function deposit(uint256 tokenId, bool stake, uint32 graceSeconds) external payable;
    function sendToClock(uint256 amount) external payable;
    function coverDebt() external;
    function retired() external view returns (bool);
}

/// @title GuardFactory
/// @notice One call puts a position under its own guard: the factory makes a fresh guard for that one position
///         (an EIP-1167 clone of PositionGuard at an address the page knows in advance), sends the caller's ETH
///         for the guard's Base callbacks to the guard itself, has the guard open the position (or take in an
///         existing NFT) for the caller, buys REACT for the guard's own clock (KyberSwap) and bridges it straight
///         to the clock's address on Reactive Network. The TimerHub on Reactive deploys that clock when it hears
///         `GuardCreated`. The guard itself is the bridge's sender, so a delivery that fails on Reactive brings the
///         REACT back to that guard (its owner resends it or takes it), never to this factory.
///
///         Every guard pays only for itself: its own ETH on Base, its own REACT on Reactive. The caller approves
///         coins or the NFT to the guard's predicted address (`nextGuard`), never to this factory.
///
///         No owner, no admin, no fees. The factory holds nothing after a call returns.
contract GuardFactory {
    address public immutable IMPLEMENTATION; // PositionGuard v2, the clone template
    address public immutable HUB; // TimerHub on Reactive Network
    bytes32 public immutable TIMER_CODEHASH; // TimerHub.timerCodeHash()
    IERC20 public immutable REACT; // REACT ERC20 on Base
    IReactBridge public immutable BRIDGE;
    address public immutable ROUTER; // KyberSwap router; the only address the factory calls with page data
    uint256 public immutable MIN_CHECK_RESERVE; // least ETH a new guard brings for its Base callbacks
    /// @notice Least REACT a new guard's clock gets. Set at deployment to at least the timer's minStart + regFee +
    ///         the Reactive-side bridge fee on that amount, so what arrives starts the clock; if it ever does not (the
    ///         bridge fee went up), the REACT waits on the clock and a top-up (`fundChecks`) starts it.
    uint256 public immutable MIN_REACT;

    /// @notice How many guards each address has made (the next one's salt).
    mapping(address user => uint256) public guardCount;
    /// @notice The owner of each guard this factory made.
    mapping(address guard => address) public ownerOf;
    /// @notice The check period each guard was made with (repeated by `announce`).
    mapping(address guard => uint32) public everyOf;
    /// @notice When `announce` last repeated a guard's GuardCreated.
    mapping(address guard => uint64) public announcedAt;
    /// @notice Least time between two announcements of the same guard (each one is a reaction the hub pays for,
    ///         ~0.03-0.04 REACT), and how many a guard gets: together less than the fee its clock pays the hub.
    uint64 public constant ANNOUNCE_GAP = 1 days;
    uint8 public constant MAX_ANNOUNCE = 10;
    /// @notice Announcements each guard has used.
    mapping(address guard => uint8) public announced;

    uint256 private locked = 1;
    /// @dev ETH that was in the factory before this call (never the caller's); only the rest is refunded.
    uint256 private held;

    /// @notice `retired` is true only when `announce` repeats it for a guard that has retired since.
    event GuardCreated(
        address indexed owner, address indexed guard, address indexed timer, uint32 checkEvery, bool retired
    );
    event ChecksFunded(address indexed guard, address indexed payer, uint256 reactBridged, uint256 reserveAdded);

    error Reentrancy();
    error TooLittleEth();
    error SwapFailed();
    error TooLittleReact(uint256 got);
    error TransferFailed();
    error BadConfig();
    error BadPeriod();
    error NotGuard();
    error NotOwner();
    error TooSoon();
    error IsRetired();

    modifier nonReentrant() {
        if (locked != 1) revert Reentrancy();
        locked = 2;
        _;
        locked = 1;
    }

    modifier refundsSurplus() {
        held = address(this).balance - msg.value;
        _;
        uint256 left = address(this).balance - held;
        if (left != 0) {
            (bool ok,) = payable(msg.sender).call{value: left}("");
            if (!ok) revert TransferFailed();
        }
    }

    struct Config {
        address implementation;
        address hub;
        bytes32 timerCodeHash;
        IERC20 react;
        IReactBridge bridge;
        address router;
        uint256 minCheckReserve;
        uint256 minReact;
    }

    /// @notice How the caller pays for the guard's checks: `checkEth` of msg.value goes to the guard (its Base
    ///         callbacks; the owner can take the rest back any time), `swapEth` buys REACT for its clock through
    ///         `swapData` (KyberSwap calldata, ETH -> REACT, recipient = this factory, at least `minReact`);
    ///         whatever msg.value is left pays the bridge fee, and the bridge's refund comes back to the caller.
    struct Funding {
        uint32 checkEvery; // 1, 2 or 4 hours
        uint256 checkEth;
        uint256 swapEth;
        bytes swapData;
        uint256 minReact;
    }

    constructor(Config memory c) {
        if (
            c.implementation == address(0) || c.hub == address(0) || c.timerCodeHash == bytes32(0)
                || c.router == address(0) || address(c.react) == address(0) || address(c.bridge) == address(0)
        ) revert BadConfig();
        IMPLEMENTATION = c.implementation;
        HUB = c.hub;
        TIMER_CODEHASH = c.timerCodeHash;
        REACT = c.react;
        BRIDGE = c.bridge;
        ROUTER = c.router;
        MIN_CHECK_RESERVE = c.minCheckReserve;
        MIN_REACT = c.minReact;
    }

    // ---- addresses known in advance ----

    /// @notice The guard `user`'s next call will make, and its clock on Reactive: approve coins or the NFT to it.
    function nextGuard(address user) external view returns (address guard, address timer) {
        guard = guardAddress(user, guardCount[user]);
        timer = timerAddress(guard);
    }

    function guardAddress(address user, uint256 n) public view returns (address) {
        return _create2Address(address(this), keccak256(abi.encode(user, n)), keccak256(_cloneCode(IMPLEMENTATION)));
    }

    function timerAddress(address guard) public view returns (address) {
        return _create2Address(HUB, bytes32(uint256(uint160(guard))), TIMER_CODEHASH);
    }

    // ---- the two doors ----

    /// @notice Door 1: put coins in. Makes the caller's new guard and opens the position in it for the caller.
    function openFor(GuardCore.OpenParams calldata p, Funding calldata f)
        external
        payable
        nonReentrant
        refundsSurplus
        returns (address guard, uint256 tokenId)
    {
        address timer;
        (guard, timer) = _make(f);
        tokenId = IGuardV2(guard).open(p);
        _buyAndBridge(f, msg.value - f.checkEth - f.swapEth, guard, MIN_REACT);
    }

    /// @notice Door 2: protect a position the caller already has (an Aero Slipstream NFT approved to the guard).
    function depositFor(uint256 tokenId, bool stake, uint32 graceSeconds, Funding calldata f)
        external
        payable
        nonReentrant
        refundsSurplus
        returns (address guard)
    {
        address timer;
        (guard, timer) = _make(f);
        IGuardV2(guard).deposit(tokenId, stake, graceSeconds);
        _buyAndBridge(f, msg.value - f.checkEth - f.swapEth, guard, MIN_REACT);
    }

    /// @notice Anyone may add ETH for a guard's Base callbacks and REACT for its clock. A retired guard takes
    ///         nothing more. ETH first settles what the guard owes the callback proxy, so its checks resume.
    function fundChecks(address guard, Funding calldata f) external payable nonReentrant refundsSurplus {
        if (ownerOf[guard] == address(0)) revert NotGuard();
        if (IGuardV2(guard).retired()) revert IsRetired();
        if (msg.value < f.checkEth + f.swapEth) revert TooLittleEth();
        if (f.checkEth != 0) {
            _send(guard, f.checkEth);
            // still short of the debt: the ETH stays on the guard and the next top-up settles it
            try IGuardV2(guard).coverDebt() {} catch {}
        }
        // a top-up only has to cover what is missing (for example a delivery short of the start by the bridge fee)
        uint256 bridged = f.swapEth == 0 ? 0 : _buyAndBridge(f, msg.value - f.checkEth - f.swapEth, guard, 0);
        emit ChecksFunded(guard, msg.sender, bridged, f.checkEth);
    }

    /// @notice The owner's way to reach their clock on Reactive from Base, at most once per ANNOUNCE_GAP: repeats
    ///         GuardCreated with the guard's state read here, on Base. The hub deploys a missing clock (already
    ///         stopped if the guard retired, so the REACT that waited for it goes straight home); an existing clock
    ///         is woken (debt settled, started once funded) or, for a retired guard, stopped and its REACT sent home.
    function announce(address guard) external {
        address owner = ownerOf[guard];
        if (owner == address(0)) revert NotGuard();
        if (msg.sender != owner) revert NotOwner();
        if (block.timestamp < announcedAt[guard] + ANNOUNCE_GAP || announced[guard] >= MAX_ANNOUNCE) revert TooSoon();
        announcedAt[guard] = uint64(block.timestamp);
        ++announced[guard];
        emit GuardCreated(owner, guard, timerAddress(guard), everyOf[guard], IGuardV2(guard).retired());
    }

    // ---- internals ----

    function _make(Funding calldata f) internal returns (address guard, address timer) {
        if (f.checkEvery != 1 hours && f.checkEvery != 2 hours && f.checkEvery != 4 hours) revert BadPeriod();
        if (f.checkEth < MIN_CHECK_RESERVE || msg.value < f.checkEth + f.swapEth) revert TooLittleEth();
        bytes memory code = _cloneCode(IMPLEMENTATION);
        bytes32 salt = keccak256(abi.encode(msg.sender, guardCount[msg.sender]++));
        assembly ("memory-safe") {
            guard := create2(0, add(code, 0x20), mload(code), salt)
        }
        if (guard == address(0)) revert BadConfig();
        timer = timerAddress(guard);
        ownerOf[guard] = msg.sender;
        everyOf[guard] = f.checkEvery;
        announcedAt[guard] = uint64(block.timestamp);
        IGuardV2(guard).initialize(msg.sender, timer);
        _send(guard, f.checkEth);
        emit GuardCreated(msg.sender, guard, timer, f.checkEvery, false);
    }

    /// @dev REACT for one guard's clock: bought with `swapEth`, handed to the guard, which bridges it to its clock
    ///      with `feeEth` as the bridge fee (the bridge returns any excess to the guard's reserve).
    function _buyAndBridge(Funding calldata f, uint256 feeEth, address guard, uint256 least)
        internal
        returns (uint256 got)
    {
        uint256 before = REACT.balanceOf(address(this));
        (bool ok,) = ROUTER.call{value: f.swapEth}(f.swapData);
        if (!ok) revert SwapFailed();
        got = REACT.balanceOf(address(this)) - before;
        if (got == 0 || got < f.minReact || got < least) revert TooLittleReact(got);
        if (!REACT.transfer(guard, got)) revert TransferFailed();
        IGuardV2(guard).sendToClock{value: feeEth}(got);
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @dev EIP-1167 minimal proxy creation code for `impl`.
    function _cloneCode(address impl) internal pure returns (bytes memory) {
        return abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3"
        );
    }

    function _create2Address(address deployer, bytes32 salt, bytes32 codeHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, codeHash)))));
    }

    /// @dev The router refunds excess ETH here; it goes back to the caller in the same call.
    ///      ETH sent here outside a call stays here; nobody can take it.
    receive() external payable {}
}
