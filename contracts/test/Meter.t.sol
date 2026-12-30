// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {Meter} from "../src/Meter.sol";

/// @dev Replays spec/vectors.json. The TypeScript, Go and Rust versions run the same file.
contract ConformanceTest is Test {
    using Meter for Meter.State;

    function test_vectors() public view {
        string memory json = vm.readFile("spec/vectors.json");
        uint256 total;
        for (uint256 i; vm.keyExistsJson(json, _at(i, "")); ++i) {
            total += _replay(json, i);
        }
        assertGt(total, 2_000, "the vector file is missing cases");
    }

    function _replay(string memory json, uint256 i) private pure returns (uint256 count) {
        uint256[] memory steps = vm.parseJsonUintArray(json, _at(i, ".steps"));
        Meter.Config memory cfg = _config(json, i, 0);
        Meter.State memory s = Meter.State({
            level: cfg.floor,
            anchor: 0,
            tracked: 0,
            updatedAt: uint40(vm.parseJsonUint(json, _at(i, ".start")))
        });
        count = steps.length / 8;
        for (uint256 k; k < steps.length; k += 8) {
            (uint256 op, uint256 time, uint256 amount) = (steps[k], steps[k + 1], steps[k + 2]);
            uint256 instant;
            if (op == 0) {
                s.advance(cfg, time);
            } else if (op == 1) {
                s.credit(cfg, time, amount);
            } else if (op == 2) {
                instant = s.spend(cfg, time, amount, steps[k + 3] == 1);
            } else if (op == 3) {
                s.restore(cfg, time, amount);
            } else if (op == 4) {
                Meter.Config memory next = _config(json, i, amount);
                s.reconfigure(cfg, next, time);
                cfg = next;
            } else {
                s.settle(cfg);
            }
            string memory where = string.concat("case ", vm.toString(i), " step ", vm.toString(k / 8));
            assertEq(instant, steps[k + 4], where);
            assertEq(s.level, steps[k + 5], where);
            assertEq(s.anchor, steps[k + 6], where);
            assertEq(s.tracked, steps[k + 7], where);
        }
    }

    function _config(string memory json, uint256 i, uint256 n) private pure returns (Meter.Config memory) {
        uint256[] memory c =
            vm.parseJsonUintArray(json, _at(i, string.concat(".configs[", vm.toString(n), "]")));
        return Meter.Config({floor: uint128(c[0]), limitBps: uint16(c[1]), window: uint32(c[2]), delay: 0});
    }

    function _at(uint256 i, string memory rest) private pure returns (string memory) {
        return string.concat(".cases[", vm.toString(i), "]", rest);
    }
}

/// @dev Properties that the design document claims, checked on random inputs.
contract MeterPropertyTest is Test {
    using Meter for Meter.State;

    uint256 private constant T0 = 1_800_000_000;

    /// Splitting an exit into many small ones within a second does not get more out.
    function testFuzz_splittingDoesNotHelp(uint128 level, uint128 total, uint8 parts) public pure {
        parts = uint8(bound(parts, 1, 32));
        Meter.Config memory cfg = Meter.Config({floor: 0, limitBps: 1_000, window: 1 days, delay: 0});
        Meter.State memory once = Meter.State(level, 0, type(uint128).max, uint40(T0));
        Meter.State memory many = Meter.State(level, 0, type(uint128).max, uint40(T0));

        uint256 wanted = uint256(total) / parts * parts;
        uint256 out;
        for (uint256 i; i < parts; ++i) {
            out += many.spend(cfg, T0, total / parts, true);
        }
        assertEq(out, once.spend(cfg, T0, wanted, true));
    }

    /// Touching the meter more often never makes the limit larger.
    function testFuzz_pokingDoesNotHelp(uint96 tracked, uint96 anchor, uint32 wait, uint32 cut) public pure {
        anchor = uint96(bound(anchor, 0, tracked));
        wait = uint32(bound(wait, 1, 60 days));
        cut = uint32(bound(cut, 0, wait));
        Meter.Config memory cfg = Meter.Config({floor: 0, limitBps: 2_500, window: 7 days, delay: 0});
        Meter.State memory direct = Meter.State(0, anchor, tracked, uint40(T0));
        Meter.State memory poked = Meter.State(0, anchor, tracked, uint40(T0));

        direct.advance(cfg, T0 + wait);
        poked.advance(cfg, T0 + cut);
        poked.advance(cfg, T0 + wait);
        assertLe(poked.anchor, direct.anchor);
        assertLe(poked.level, direct.level);
    }

    /// The bound from the design document: what leaves is at most the starting level, plus what came in, plus
    /// one full bucket per window of elapsed time.
    function testFuzz_lossIsBounded(uint256 seed, uint96 tvl, uint16 limitBps, uint32 window) public pure {
        limitBps = uint16(bound(limitBps, 0, 10_000));
        window = uint32(bound(window, 1 hours, 30 days));
        Meter.Config memory cfg = Meter.Config({floor: 0, limitBps: limitBps, window: window, delay: 0});
        Meter.State memory s = Meter.State(0, tvl, tvl, uint40(T0));
        s.advance(cfg, T0 + window);

        uint256 time = T0 + window;
        uint256 allowed = s.level;
        uint256 out;
        uint256 largestCap = Meter.capacity(cfg, s.anchor);
        for (uint256 i; i < 24; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 wait = seed % 3 == 0 ? 0 : (seed >> 8) % (window / 2);
            uint256 amount = (seed >> 64) % (uint256(tvl) + 1);
            time += wait;
            if ((seed >> 200) % 4 == 0) {
                s.credit(cfg, time, amount);
                allowed += amount;
            } else {
                out += s.spend(cfg, time, amount, true);
            }
            uint256 cap = Meter.capacity(cfg, s.anchor);
            // The capacity may peak inside a step, right before an outflow lowers the anchor.
            uint256 peak = Meter.capacity(cfg, uint256(s.tracked) + amount);
            largestCap = cap > largestCap ? cap : largestCap;
            largestCap = peak > largestCap ? peak : largestCap;
            allowed += largestCap * wait / window + 1;
            assertLe(out, allowed);
            assertLe(s.anchor, s.tracked);
        }
    }
}
