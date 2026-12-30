// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {DriftGaze} from "../src/gazes/DriftGaze.sol";
import {BaseTest} from "./Base.t.sol";
import {LeakyPlainVault} from "./mocks/Mocks.sol";

/// @dev Not part of the normal run: FOUNDRY_PROFILE=gas forge test
contract GasReport is BaseTest {
    function test_gasOfAWithdrawal() public {
        LeakyPlainVault plain = new LeakyPlainVault(token);
        token.mint(alice, TVL + 1); // one unit stays, so that her balance is never empty
        vm.startPrank(alice);
        token.approve(address(plain), TVL);
        plain.deposit(TVL, alice);

        vault.withdraw(1e18, alice, alice); // the first one of all fills an empty storage slot, for 17,100 gas more

        plain.withdraw(100e18, alice, alice);
        vm.snapshotGasLastCall("1 plain vault");
        skip(1 hours); // the meter has to catch up, as it usually does
        vault.withdraw(100e18, alice, alice);
        vm.snapshotGasLastCall("2 guarded, within the limit");
        vm.stopPrank();

        bytes memory sharePrice = abi.encodeCall(IERC4626.convertToAssets, (1e18));
        _addGaze(address(new DriftGaze(address(vault), sharePrice, 100, 50)));
        vm.startPrank(alice);
        skip(1 hours);
        vault.withdraw(100e18, alice, alice);
        vm.snapshotGasLastCall("3 guarded, with a gaze");
        skip(1 hours);
        vault.withdraw(5_000e18, alice, alice);
        vm.snapshotGasLastCall("4 guarded, with a gaze and a delayed part");
        vm.stopPrank();
    }
}
