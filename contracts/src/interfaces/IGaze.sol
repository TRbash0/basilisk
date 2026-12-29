// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IGaze
/// @notice A check that can turn an instant exit into a delayed one.
/// @dev Basilisk calls a gaze with a gas cap and a static call. A gaze that reverts, runs out of gas or returns
/// anything other than `true` counts as "not clear". The exit is then delayed; it is never refused.
interface IGaze {
    /// @param asset  Token that is leaving.
    /// @param to     Who receives it.
    /// @param amount How much, in token units.
    /// @return True when nothing looks wrong.
    function clear(address asset, address to, uint256 amount) external view returns (bool);
}
