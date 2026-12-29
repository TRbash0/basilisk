// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IGaze} from "../interfaces/IGaze.sol";

/// @title SolvencyGaze
/// @notice Not clear when what a protocol owns no longer covers what it owes.
/// @dev Both numbers come from view calls and must use the same unit. `minBps` is the smallest acceptable
/// assets / liabilities ratio; 10_000 means fully covered. A few basis points of slack avoid rounding alarms.
contract SolvencyGaze is IGaze {
    address public immutable assetsTarget;
    address public immutable liabilitiesTarget;
    uint256 public immutable minBps;

    bytes public assetsQuery;
    bytes public liabilitiesQuery;

    constructor(
        address assetsTarget_,
        bytes memory assetsQuery_,
        address liabilitiesTarget_,
        bytes memory liabilitiesQuery_,
        uint256 minBps_
    ) {
        assetsTarget = assetsTarget_;
        assetsQuery = assetsQuery_;
        liabilitiesTarget = liabilitiesTarget_;
        liabilitiesQuery = liabilitiesQuery_;
        minBps = minBps_;
    }

    /// @inheritdoc IGaze
    function clear(address, address, uint256) external view returns (bool) {
        uint256 owned = _read(assetsTarget, assetsQuery);
        uint256 owed = _read(liabilitiesTarget, liabilitiesQuery);
        return owned * 10_000 >= owed * minBps;
    }

    /// @dev A failed read reverts, which Basilisk treats as "not clear".
    function _read(address target, bytes memory query) private view returns (uint256) {
        (bool ok, bytes memory ret) = target.staticcall(query);
        require(ok && ret.length >= 32);
        return abi.decode(ret, (uint256));
    }
}
