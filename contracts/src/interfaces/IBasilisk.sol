// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IBasilisk
/// @notice The three calls a protected contract makes. See `BasiliskGuarded` for a ready-made wrapper.
interface IBasilisk {
    /// @notice Report tokens that entered the protocol.
    function onInflow(address asset, uint256 amount) external;

    /// @notice Ask how much of an outflow may leave now. Call it before you change your own accounting, so
    /// that the gazes see a consistent state.
    /// @return instant Send this much to `to` yourself. Pass the rest to `quarantine`.
    function onOutflow(address asset, address to, uint256 amount) external returns (uint256 instant);

    /// @notice Hand over the delayed part. Pulls `amount` from the caller and opens a claim for `to`.
    function quarantine(address asset, address to, uint256 amount) external returns (uint256 id);
}
