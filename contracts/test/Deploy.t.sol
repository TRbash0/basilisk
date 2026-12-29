// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {Basilisk} from "../src/Basilisk.sol";
import {GuardedVault} from "../src/examples/GuardedVault.sol";
import {MockToken} from "./mocks/Mocks.sol";

contract DeployTest is Test {
    function test_theScriptLeavesASealedAndWorkingSetup() public {
        vm.warp(1_800_000_000);
        MockToken token = new MockToken();
        address owner = makeAddr("multisig");
        address guardian = makeAddr("bot");
        address alice = makeAddr("alice");
        vm.setEnv("ASSET", vm.toString(address(token)));
        vm.setEnv("OWNER", vm.toString(owner));
        vm.setEnv("GUARDIAN", vm.toString(guardian));
        (Basilisk basilisk, GuardedVault vault,) = new Deploy().run();

        assertTrue(basilisk.isSealed());
        assertEq(basilisk.guardian(), guardian);
        assertEq(basilisk.gazesOf(address(token)).length, 1);
        vm.prank(owner);
        basilisk.acceptOwnership();

        token.mint(alice, 1_000e18);
        vm.startPrank(alice);
        token.approve(address(vault), 1_000e18);
        vault.deposit(1_000e18, alice);
        skip(1 days);
        vault.withdraw(300e18, alice, alice);
        assertEq(token.balanceOf(alice), 100e18);
        assertEq(basilisk.claimOf(1).amount, 200e18);
    }
}
