// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IGaze} from "../interfaces/IGaze.sol";

/// @title DriftGaze
/// @notice Watches one number that should not jump: a share price, a total supply, an exchange rate.
/// @dev The number is read with a view call and compared with a checkpoint. The tolerance widens with time, so an
/// honest trend passes and a false alarm ends by itself. `poke` moves the checkpoint to the current value, but
/// only while that value is within the tolerance, so an attacker cannot poke a manipulated value in.
contract DriftGaze is IGaze {
    uint256 private constant BPS = 10_000;

    address public immutable target;
    uint256 public immutable baseBps; // tolerance right after a checkpoint
    uint256 public immutable bpsPerDay; // tolerance added per day since then

    bytes public query;
    uint256 public checkpoint;
    uint256 public checkpointAt;

    event Checkpoint(uint256 value);

    error OutOfTolerance(uint256 value);
    error TooSoon();
    error UnreadableValue();

    constructor(address target_, bytes memory query_, uint256 baseBps_, uint256 bpsPerDay_) {
        target = target_;
        query = query_;
        baseBps = baseBps_;
        bpsPerDay = bpsPerDay_;
        (bool ok, uint256 value) = read();
        if (!ok || value == 0) revert UnreadableValue();
        checkpoint = value;
        checkpointAt = block.timestamp;
        emit Checkpoint(value);
    }

    /// @inheritdoc IGaze
    function clear(address, address, uint256) external view returns (bool) {
        (bool ok, uint256 value) = read();
        return ok && _within(value);
    }

    /// @notice Anyone may refresh the checkpoint, at most once a day.
    function poke() external {
        if (block.timestamp < checkpointAt + 1 days) revert TooSoon();
        (bool ok, uint256 value) = read();
        if (!ok || value == 0) revert UnreadableValue();
        if (!_within(value)) revert OutOfTolerance(value);
        checkpoint = value;
        checkpointAt = block.timestamp;
        emit Checkpoint(value);
    }

    function read() public view returns (bool, uint256) {
        (bool ok, bytes memory ret) = target.staticcall(query);
        if (!ok || ret.length < 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    function toleranceBps() public view returns (uint256) {
        return baseBps + bpsPerDay * (block.timestamp - checkpointAt) / 1 days;
    }

    function _within(uint256 value) private view returns (bool) {
        uint256 old = checkpoint;
        uint256 change = value > old ? value - old : old - value;
        // Divide instead of multiplying `change`, so that a huge value cannot overflow and revert.
        return change <= old / BPS * toleranceBps() + old % BPS * toleranceBps() / BPS;
    }
}
