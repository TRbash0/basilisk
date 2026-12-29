// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IGaze} from "../interfaces/IGaze.sol";

interface IPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title FeedGaze
/// @notice Not clear when a Chainlink-style price feed is stale, broken, or far from a second feed.
contract FeedGaze is IGaze {
    IPriceFeed public immutable primary;
    IPriceFeed public immutable secondary; // may be the zero address: then only freshness is checked
    uint256 public immutable maxAge;
    uint256 public immutable maxSpreadBps;
    uint256 private immutable _primaryScale;
    uint256 private immutable _secondaryScale;

    constructor(IPriceFeed primary_, IPriceFeed secondary_, uint256 maxAge_, uint256 maxSpreadBps_) {
        primary = primary_;
        secondary = secondary_;
        maxAge = maxAge_;
        maxSpreadBps = maxSpreadBps_;
        // Bring both feeds to 18 decimals.
        _primaryScale = 10 ** (18 - primary_.decimals());
        _secondaryScale = address(secondary_) == address(0) ? 0 : 10 ** (18 - secondary_.decimals());
    }

    /// @inheritdoc IGaze
    function clear(address, address, uint256) external view returns (bool) {
        (bool ok, uint256 a) = _price(primary, _primaryScale);
        if (!ok) return false;
        if (address(secondary) == address(0)) return true;
        (bool okRef, uint256 b) = _price(secondary, _secondaryScale);
        if (!okRef) return false;
        uint256 spread = a > b ? a - b : b - a;
        return spread * 10_000 <= b * maxSpreadBps;
    }

    function _price(IPriceFeed source, uint256 scale) private view returns (bool, uint256) {
        (, int256 answer,, uint256 updatedAt,) = source.latestRoundData();
        if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxAge) {
            return (false, 0);
        }
        return (true, uint256(answer) * scale);
    }
}
