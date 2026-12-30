// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {SlotDerivation} from "@openzeppelin/contracts/utils/SlotDerivation.sol";
import {TransientSlot} from "@openzeppelin/contracts/utils/TransientSlot.sol";

import {IBasilisk} from "./interfaces/IBasilisk.sol";
import {IGaze} from "./interfaces/IGaze.sol";
import {Meter} from "./Meter.sol";

/// @title Basilisk
/// @notice Limits how fast value can leave a protocol. It never answers "no" to an exit, only "not yet".
///
/// Each protocol deploys its own instance. An exit within the limit is instant. Whatever is above the limit, or
/// looks suspicious to a gaze, is held here for a fixed delay and then paid to the same recipient.
///
/// What the two keys can do once the setup is sealed:
///  - The guardian (a bot or an on-call person) can only slow things down, for a limited time.
///  - The owner (a multisig) can tighten the limits at once. Loosening them takes CHANGE_DELAY.
///  - Taking a delayed amount back needs both: the guardian holds the claim, the owner claws it back. The money
///    then returns to the contract it came from. Nobody can send it anywhere else.
///
/// The longest an exit can take is therefore MAX_DELAY + HOLD_TIME, unless both keys act against it.
contract Basilisk is IBasilisk, Ownable2Step, ReentrancyGuardTransient {
    using Meter for Meter.State;
    using SafeERC20 for IERC20;
    using SlotDerivation for bytes32;
    using TransientSlot for *;

    enum Membership {
        Unknown,
        Active,
        Retired
    }

    enum Status {
        None,
        Pending,
        Held,
        Released,
        ClawedBack
    }

    struct Claim {
        address asset;
        uint40 releaseAt;
        Status status;
        address to;
        address source;
        uint128 amount;
    }

    struct Change {
        uint64 readyAt;
        bool guardianMayCancel;
    }

    uint256 public constant MIN_WINDOW = 1 hours;
    uint256 public constant MAX_WINDOW = 30 days;
    uint256 public constant MIN_DELAY = 1 hours;
    uint256 public constant MAX_DELAY = 7 days;
    uint256 public constant HOLD_TIME = 3 days;
    uint256 public constant FREEZE_TIME = 1 days;
    uint256 public constant FREEZE_COOLDOWN = 3 days;
    uint256 public constant CHANGE_DELAY = 2 days;
    uint256 public constant CHANGE_GRACE = 7 days;
    /// @notice Replacing the guardian takes longer than the longest exit. Whoever leaves when it is announced is
    /// paid before a stolen owner key could hold both roles.
    uint256 public constant GUARDIAN_DELAY = MAX_DELAY + HOLD_TIME;
    uint256 public constant MAX_GAZES = 4;
    uint256 public constant GAZE_GAS = 100_000;

    /// @dev Transient mapping from asset to what its level has above the capacity. It ends with the transaction.
    bytes32 private constant EXCESS = keccak256("basilisk.excess");

    address public guardian;
    bool public isSealed;
    uint40 public frozenUntil;
    uint40 public nextFreezeAt;
    uint256 public claimCount;

    mapping(address target => Membership) public membershipOf;
    mapping(address asset => uint256) public quarantined;
    mapping(bytes32 id => Change) public changes;

    mapping(address asset => Meter.Config) private _configs;
    mapping(address asset => Meter.State) private _meters;
    mapping(address asset => address[]) private _gazes;
    mapping(uint256 id => Claim) private _claims;

    event Inflow(address indexed asset, address indexed source, uint256 amount);
    event Outflow(
        address indexed asset,
        address indexed source,
        address indexed to,
        uint256 instant,
        uint256 delayed,
        bool calm
    );
    event Quarantined(
        uint256 indexed id,
        address indexed asset,
        address indexed to,
        address source,
        uint256 amount,
        uint256 releaseAt
    );
    event Released(uint256 indexed id, address indexed to, uint256 amount);
    event Held(uint256 indexed id, uint256 releaseAt);
    event Unheld(uint256 indexed id, uint256 releaseAt);
    event ClawedBack(uint256 indexed id, address indexed source, uint256 amount);
    event Redirected(uint256 indexed id, address indexed from, address indexed to);
    event Frozen(uint256 until);
    event Unfrozen();
    event Seeded(address indexed asset, uint256 balance);
    event Sealed();
    event ConfigSet(address indexed asset, uint128 floor, uint16 limitBps, uint32 window, uint32 delay);
    event ProtectedSet(address indexed target, bool enabled);
    event GazeAdded(address indexed asset, address indexed gaze);
    event GazeRemoved(address indexed asset, address indexed gaze);
    event GuardianSet(address indexed guardian);
    event ChangeQueued(bytes32 indexed id, uint256 readyAt, bytes data);
    event ChangeApplied(bytes32 indexed id);
    event ChangeCancelled(bytes32 indexed id);

    error AlreadySealed();
    error AssetNotConfigured(address asset);
    error BadConfig();
    error BadGaze(address gaze);
    error BadRecipient();
    error GuardianIsOwner();
    error NotAuthorized();
    error NotHeld(uint256 id);
    error NotOpen(uint256 id);
    error NotPending(uint256 id);
    error TooEarly(uint256 readyAt);
    error TooLate(uint256 deadline);
    error UnknownChange(bytes32 id);

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert NotAuthorized();
        _;
    }

    constructor(address owner_, address guardian_) Ownable(owner_) {
        _setGuardian(guardian_);
    }

    // ------------------------------------------------------------------ calls from the protected protocol

    /// @inheritdoc IBasilisk
    function onInflow(address asset, uint256 amount) external {
        if (!_callerIsActive()) return;
        Meter.Config memory cfg = configOf(asset);
        Meter.State memory s = _load(asset);
        s.credit(cfg, block.timestamp, amount);
        _store(asset, cfg, s);
        emit Inflow(asset, msg.sender, amount);
    }

    /// @inheritdoc IBasilisk
    function onOutflow(address asset, address to, uint256 amount)
        external
        nonReentrant
        returns (uint256 instant)
    {
        if (!_callerIsActive()) return amount;
        Meter.Config memory cfg = configOf(asset);
        bool calm = _isCalm(asset, to, amount);
        Meter.State memory s = _load(asset);
        instant = s.spend(cfg, block.timestamp, amount, calm);
        _store(asset, cfg, s);
        emit Outflow(asset, msg.sender, to, instant, amount - instant, calm);
    }

    /// @inheritdoc IBasilisk
    function quarantine(address asset, address to, uint256 amount)
        external
        nonReentrant
        returns (uint256 id)
    {
        if (!isProtected(msg.sender)) revert NotAuthorized();
        Meter.Config memory cfg = configOf(asset);

        // Record what arrives. A token that takes a fee on transfer delivers less than `amount`.
        uint256 before = IERC20(asset).balanceOf(address(this));
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
        uint128 received = SafeCast.toUint128(IERC20(asset).balanceOf(address(this)) - before);

        id = ++claimCount;
        uint40 releaseAt = uint40(block.timestamp + cfg.delay);
        _claims[id] = Claim({
            asset: asset,
            releaseAt: releaseAt,
            status: Status.Pending,
            to: to,
            source: msg.sender,
            amount: received
        });
        quarantined[asset] += received;
        emit Quarantined(id, asset, to, msg.sender, received, releaseAt);
    }

    // ------------------------------------------------------------------ claims

    /// @notice Pays a claim once its time has come. Anyone may call it; the money goes to the recipient.
    function release(uint256 id) external nonReentrant {
        Claim storage c = _claims[id];
        if (!_isOpen(c)) revert NotOpen(id);
        if (block.timestamp < c.releaseAt) revert TooEarly(c.releaseAt);
        c.status = Status.Released;
        emit Released(id, c.to, c.amount);
        _pay(c.asset, c.to, c.amount);
    }

    /// @notice Lets the recipient choose another address, for example when the token blocks the first one.
    function redirect(uint256 id, address to) external {
        Claim storage c = _claims[id];
        if (!_isOpen(c)) revert NotOpen(id);
        if (msg.sender != c.to) revert NotAuthorized();
        if (to == address(0) || to == address(this)) revert BadRecipient();
        emit Redirected(id, c.to, to);
        c.to = to;
    }

    // ------------------------------------------------------------------ guardian

    /// @notice Sends every exit through the delay for FREEZE_TIME. It ends by itself and needs a cooldown.
    function freeze() external onlyGuardian {
        if (block.timestamp < nextFreezeAt) revert TooEarly(nextFreezeAt);
        frozenUntil = uint40(block.timestamp + FREEZE_TIME);
        nextFreezeAt = uint40(block.timestamp + FREEZE_TIME + FREEZE_COOLDOWN);
        emit Frozen(frozenUntil);
    }

    function unfreeze() external {
        if (msg.sender != guardian && msg.sender != owner()) revert NotAuthorized();
        frozenUntil = uint40(block.timestamp);
        emit Unfrozen();
    }

    /// @notice Adds HOLD_TIME to a claim, once, so that the owner can look at it.
    function hold(uint256 id) external onlyGuardian {
        Claim storage c = _claims[id];
        if (c.status != Status.Pending) revert NotPending(id);
        if (block.timestamp >= c.releaseAt) revert TooLate(c.releaseAt);
        c.status = Status.Held;
        c.releaseAt += uint40(HOLD_TIME);
        emit Held(id, c.releaseAt);
    }

    /// @notice Takes a hold back after a false alarm.
    function unhold(uint256 id) external onlyGuardian {
        Claim storage c = _claims[id];
        if (c.status != Status.Held) revert NotHeld(id);
        c.status = Status.Pending;
        c.releaseAt -= uint40(HOLD_TIME);
        emit Unheld(id, c.releaseAt);
    }

    // ------------------------------------------------------------------ owner

    /// @notice Returns a held claim to the contract it came from.
    function clawback(uint256 id) external onlyOwner nonReentrant {
        Claim storage c = _claims[id];
        if (c.status != Status.Held) revert NotHeld(id);
        if (block.timestamp >= c.releaseAt) revert TooLate(c.releaseAt);
        c.status = Status.ClawedBack;

        Meter.Config memory cfg = _configs[c.asset];
        Meter.State memory s = _load(c.asset);
        s.restore(cfg, block.timestamp, c.amount);
        _store(c.asset, cfg, s);

        emit ClawedBack(id, c.source, c.amount);
        _pay(c.asset, c.source, c.amount);
    }

    /// @notice Sets the limits of an asset. A stricter configuration, or the first one, applies at once.
    function setConfig(address asset, Meter.Config calldata cfg) external onlyOwner {
        if (
            cfg.limitBps > Meter.BPS || cfg.window < MIN_WINDOW || cfg.window > MAX_WINDOW
                || cfg.delay < MIN_DELAY || cfg.delay > MAX_DELAY
        ) revert BadConfig();

        Meter.Config memory old = _configs[asset];
        Meter.State memory s;
        if (old.window == 0) {
            s = Meter.State({level: cfg.floor, anchor: 0, tracked: 0, updatedAt: uint40(block.timestamp)});
        } else {
            bool stricter = cfg.floor <= old.floor && cfg.limitBps <= old.limitBps && cfg.window >= old.window
                && cfg.delay >= old.delay;
            if (!stricter && !_isDue(CHANGE_DELAY, true)) return;
            s = _load(asset);
            s.reconfigure(old, cfg, block.timestamp);
        }
        _configs[asset] = cfg;
        _store(asset, cfg, s);
        emit ConfigSet(asset, cfg.floor, cfg.limitBps, cfg.window, cfg.delay);
    }

    /// @notice Adds or removes a protected contract.
    /// @dev Both directions wait. A new contract could report inflows that never happened, and the exits of a
    /// removed one are no longer limited.
    function setProtected(address target, bool enabled) external onlyOwner {
        if (!_isDue(CHANGE_DELAY, true)) return;
        membershipOf[target] = enabled ? Membership.Active : Membership.Retired;
        emit ProtectedSet(target, enabled);
    }

    /// @notice Adds a check. It can only delay exits, so it applies at once.
    function addGaze(address asset, address gaze) external onlyOwner {
        address[] storage list = _gazes[asset];
        if (list.length == MAX_GAZES || gaze.code.length == 0) revert BadGaze(gaze);
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == gaze) revert BadGaze(gaze);
        }
        list.push(gaze);
        emit GazeAdded(asset, gaze);
    }

    function removeGaze(address asset, address gaze) external onlyOwner {
        if (!_isDue(CHANGE_DELAY, true)) return;
        address[] storage list = _gazes[asset];
        for (uint256 i; i < list.length; ++i) {
            if (list[i] != gaze) continue;
            list[i] = list[list.length - 1];
            list.pop();
            emit GazeRemoved(asset, gaze);
            return;
        }
        revert BadGaze(gaze);
    }

    /// @notice Replaces the guardian. The guardian cannot cancel this one, or a stolen key could never be removed.
    function setGuardian(address newGuardian) external onlyOwner {
        if (!_isDue(GUARDIAN_DELAY, false)) return;
        _setGuardian(newGuardian);
    }

    /// @notice Setup only: start from the balance the protocol already holds.
    function seed(address asset, uint128 balance) external onlyOwner {
        if (isSealed) revert AlreadySealed();
        Meter.Config memory cfg = configOf(asset);
        Meter.State memory s = Meter.State({
            level: uint128(Meter.capacity(cfg, balance)),
            anchor: balance,
            tracked: balance,
            updatedAt: uint40(block.timestamp)
        });
        _store(asset, cfg, s);
        emit Seeded(asset, balance);
    }

    /// @notice Ends the setup. From here on, everything that weakens the protection waits CHANGE_DELAY.
    function seal() external onlyOwner {
        if (isSealed) revert AlreadySealed();
        isSealed = true;
        emit Sealed();
    }

    function cancelChange(bytes32 id) external {
        Change memory change = changes[id];
        if (change.readyAt == 0) revert UnknownChange(id);
        if (msg.sender != owner() && !(msg.sender == guardian && change.guardianMayCancel)) {
            revert NotAuthorized();
        }
        delete changes[id];
        emit ChangeCancelled(id);
    }

    // ------------------------------------------------------------------ views

    /// @notice What `onOutflow` would answer right now.
    function quote(address asset, address to, uint256 amount)
        external
        view
        returns (uint256 instant, uint256 delayed)
    {
        Meter.Config memory cfg = configOf(asset);
        Meter.State memory s = _load(asset);
        instant = s.spend(cfg, block.timestamp, amount, _isCalm(asset, to, amount));
        delayed = amount - instant;
    }

    function configOf(address asset) public view returns (Meter.Config memory cfg) {
        cfg = _configs[asset];
        if (cfg.window == 0) revert AssetNotConfigured(asset);
    }

    /// @notice The stored state. Use `quote`, or the SDK, for the state at the current time.
    function meterOf(address asset) external view returns (Meter.State memory) {
        return _meters[asset];
    }

    function gazesOf(address asset) external view returns (address[] memory) {
        return _gazes[asset];
    }

    function claimOf(uint256 id) external view returns (Claim memory) {
        return _claims[id];
    }

    function isProtected(address target) public view returns (bool) {
        return membershipOf[target] == Membership.Active;
    }

    function isFrozen() public view returns (bool) {
        return block.timestamp < frozenUntil;
    }

    // ------------------------------------------------------------------ internals

    function _load(address asset) private view returns (Meter.State memory s) {
        s = _meters[asset];
        s.level += uint128(EXCESS.deriveMapping(asset).asUint256().tload());
    }

    /// @dev What the level has above the capacity stays usable for the rest of this transaction only.
    function _store(address asset, Meter.Config memory cfg, Meter.State memory s) private {
        EXCESS.deriveMapping(asset).asUint256().tstore(s.settle(cfg));
        _meters[asset] = s;
    }

    /// @dev One address holding both keys could claw back honest claims, so neither path may lead there.
    function _transferOwnership(address newOwner) internal override {
        if (newOwner != address(0) && newOwner == guardian) revert GuardianIsOwner();
        super._transferOwnership(newOwner);
    }

    function _setGuardian(address newGuardian) private {
        if (newGuardian != address(0) && newGuardian == owner()) revert GuardianIsOwner();
        guardian = newGuardian;
        emit GuardianSet(newGuardian);
    }

    /// @dev A caller that was never added is an integration mistake, and that has to be loud. One that was removed
    /// is let through: ending the protection must not lock anybody in.
    function _callerIsActive() private view returns (bool) {
        Membership m = membershipOf[msg.sender];
        if (m == Membership.Unknown) revert NotAuthorized();
        return m == Membership.Active;
    }

    function _isOpen(Claim storage c) private view returns (bool) {
        return c.status == Status.Pending || c.status == Status.Held;
    }

    function _pay(address asset, address to, uint256 amount) private {
        quarantined[asset] -= amount;
        IERC20(asset).safeTransfer(to, amount);
    }

    /// @dev Two-step changes without a queue contract: the first call announces, the same call again applies.
    /// The change is identified by its calldata. An announcement that nobody uses expires.
    function _isDue(uint256 delay, bool guardianMayCancel) private returns (bool) {
        if (!isSealed) return true;
        bytes32 id = keccak256(msg.data);
        uint256 readyAt = changes[id].readyAt;
        if (readyAt == 0 || block.timestamp > readyAt + CHANGE_GRACE) {
            readyAt = block.timestamp + delay;
            changes[id] = Change({readyAt: uint64(readyAt), guardianMayCancel: guardianMayCancel});
            emit ChangeQueued(id, readyAt, msg.data);
            return false;
        }
        if (block.timestamp < readyAt) revert TooEarly(readyAt);
        delete changes[id];
        emit ChangeApplied(id);
        return true;
    }

    function _isCalm(address asset, address to, uint256 amount) private view returns (bool) {
        if (isFrozen()) return false;
        address[] storage list = _gazes[asset];
        uint256 n = list.length;
        if (n == 0) return true;
        bytes memory data = abi.encodeCall(IGaze.clear, (asset, to, amount));
        for (uint256 i; i < n; ++i) {
            if (!_isClear(list[i], data)) return false;
        }
        return true;
    }

    /// @dev Copies at most one word back, so a gaze cannot make the caller pay for a huge return value.
    /// A gas limit that is too low cannot turn a healthy exit into a delayed one: a gaze that runs dry leaves
    /// 1/64 of the gas, and that is not enough to finish `onOutflow`. The transaction fails instead.
    function _isClear(address gaze, bytes memory data) private view returns (bool ok) {
        assembly ("memory-safe") {
            let success := staticcall(GAZE_GAS, gaze, add(data, 0x20), mload(data), 0, 0x20)
            ok := and(and(success, gt(returndatasize(), 0x1f)), eq(mload(0), 1))
        }
    }
}
