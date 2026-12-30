// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @title Meter
/// @notice Decides how much of an asset may leave a protocol right now.
/// @dev The meter is a bucket that refills with time. Its size follows the protocol's balance, but through
/// `anchor`, a slow copy of it: the anchor needs time to rise and falls at once. A large deposit therefore
/// cannot buy a larger instant exit in the same moment.
///
/// The rules are written down in spec/SPEC.md. The Python, TypeScript, Go and Rust versions in this
/// repository replay the same spec/vectors.json, so a change here has to be made in all of them.
library Meter {
    uint256 internal constant BPS = 10_000;

    struct Config {
        uint128 floor; // burst that is available whatever the balance is, in token units
        uint16 limitBps; // burst as a share of the anchor
        uint32 window; // seconds an empty bucket needs to refill
        uint32 delay; // seconds a delayed amount waits in quarantine
    }

    struct State {
        uint128 level; // may leave now
        uint128 anchor; // slow copy of `tracked`, never above it
        uint128 tracked; // inflows minus outflows, as reported by the protocol
        uint40 updatedAt;
    }

    /// @notice Size of a full bucket.
    function capacity(Config memory cfg, uint256 anchor) internal pure returns (uint256) {
        uint256 share = anchor * cfg.limitBps / BPS;
        return share > cfg.floor ? share : cfg.floor;
    }

    /// @notice Moves the state forward to `time`.
    function advance(State memory s, Config memory cfg, uint256 time) internal pure {
        uint256 elapsed = time - s.updatedAt;
        if (elapsed == 0) return;
        if (elapsed > cfg.window) elapsed = cfg.window;

        // Both casts are safe: the anchor stays at or below `tracked`, the level at or below the capacity.
        s.anchor += uint128(uint256(s.tracked - s.anchor) * elapsed / cfg.window);
        uint256 cap = capacity(cfg, s.anchor);
        uint256 refilled = s.level + cap * elapsed / cfg.window;
        s.level = uint128(refilled < cap ? refilled : cap);
        s.updatedAt = uint40(time);
    }

    /// @notice Records an inflow.
    /// @dev The level may rise above the capacity until the transaction ends. A deposit and a withdrawal in one
    /// transaction then cancel out, so a flash loan cannot empty the bucket for everyone else.
    function credit(State memory s, Config memory cfg, uint256 time, uint256 amount) internal pure {
        advance(s, cfg, time);
        s.tracked = SafeCast.toUint128(s.tracked + amount);
        s.level = SafeCast.toUint128(s.level + amount);
    }

    /// @notice Ends a transaction: cuts the level back to the capacity and returns what was above it.
    /// @dev Without this, a thief who comes right behind a large deposit could leave with all of it.
    function settle(State memory s, Config memory cfg) internal pure returns (uint256 excess) {
        uint256 cap = capacity(cfg, s.anchor);
        if (s.level > cap) (excess, s.level) = (s.level - cap, uint128(cap));
    }

    /// @notice Records an outflow and returns the part that may leave now. The rest has to wait.
    /// @param calm False when the exit looks suspicious. Then nothing leaves now and the level is not used.
    function spend(State memory s, Config memory cfg, uint256 time, uint256 amount, bool calm)
        internal
        pure
        returns (uint256 instant)
    {
        advance(s, cfg, time);
        if (calm) {
            instant = amount < s.level ? amount : s.level;
            s.level -= uint128(instant);
        }
        // An asset can earn yield that was never reported, so an outflow may exceed what was tracked.
        s.tracked = amount < s.tracked ? s.tracked - uint128(amount) : 0;
        if (s.anchor > s.tracked) s.anchor = s.tracked;
    }

    /// @notice Switches to another configuration. Elapsed time is settled under the old one first.
    /// @dev Cutting the level here makes a stricter limit work within the same block, not from the next one.
    function reconfigure(State memory s, Config memory old, Config memory cfg, uint256 time) internal pure {
        advance(s, old, time);
        settle(s, cfg);
    }

    /// @notice Records a delayed amount that came back. It never used the level, so it does not refill it.
    function restore(State memory s, Config memory cfg, uint256 time, uint256 amount) internal pure {
        advance(s, cfg, time);
        s.tracked = SafeCast.toUint128(s.tracked + amount);
    }
}
