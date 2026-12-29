// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {Basilisk} from "../src/Basilisk.sol";
import {Meter} from "../src/Meter.sol";
import {LeakyGuardedVault, MockToken} from "./mocks/Mocks.sol";

/// @dev A vault with 10,000 tokens of honest money, limited to 10% per day, with a one-day delay.
abstract contract BaseTest is Test {
    uint256 internal constant TVL = 10_000e18;
    uint256 internal constant BURST = 1_000e18;

    address internal owner = makeAddr("owner");
    address internal guardian = makeAddr("guardian");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal mallory = makeAddr("mallory");

    MockToken internal token;
    Basilisk internal basilisk;
    LeakyGuardedVault internal vault;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        token = _newToken();
        basilisk = new Basilisk(owner, guardian);
        vault = new LeakyGuardedVault(token, basilisk);

        vm.startPrank(owner);
        basilisk.setConfig(address(token), _config());
        basilisk.setProtected(address(vault), true);
        vm.stopPrank();

        _deposit(alice, TVL);
        skip(1 days); // the anchor catches up with the deposit
        vm.prank(owner);
        basilisk.seal();
    }

    function _newToken() internal virtual returns (MockToken) {
        return new MockToken();
    }

    function _config() internal pure returns (Meter.Config memory) {
        return Meter.Config({floor: 0, limitBps: 1_000, window: 1 days, delay: 1 days});
    }

    function _deposit(address who, uint256 amount) internal {
        token.mint(who, amount);
        vm.startPrank(who);
        token.approve(address(vault), amount);
        vault.deposit(amount, who);
        vm.stopPrank();
    }

    function _withdraw(address who, uint256 amount) internal returns (uint256 received) {
        uint256 before = token.balanceOf(who);
        vm.prank(who);
        vault.withdraw(amount, who, who);
        received = token.balanceOf(who) - before;
    }

    function _addGaze(address gaze) internal {
        vm.prank(owner);
        basilisk.addGaze(address(token), gaze);
    }
}
