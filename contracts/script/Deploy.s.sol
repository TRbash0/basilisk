// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {Basilisk} from "../src/Basilisk.sol";
import {Meter} from "../src/Meter.sol";
import {GuardedVault} from "../src/examples/GuardedVault.sol";
import {DriftGaze} from "../src/gazes/DriftGaze.sol";

/// @notice Sets up a guarded vault in the right order. Without `--broadcast` it only simulates:
/// ASSET=0x.. OWNER=0x.. GUARDIAN=0x.. forge script Deploy --rpc-url <url> --sender <deployer>
///
/// The order matters. Everything that loosens the limits is free until `seal` and takes two days afterwards, so
/// `seal` comes last, and ownership is handed over only to an address that proves it can accept it.
contract Deploy is Script {
    function run() external returns (Basilisk basilisk, GuardedVault vault, DriftGaze sharePrice) {
        IERC20 asset = IERC20(vm.envAddress("ASSET"));
        address owner = vm.envAddress("OWNER");
        address guardian = vm.envAddress("GUARDIAN");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        basilisk = new Basilisk(deployer, guardian);
        vault = new GuardedVault(asset, basilisk, "Guarded Vault", "gVAULT");
        // 1% at once, and 0.5% more for every day without a new checkpoint.
        sharePrice = new DriftGaze(address(vault), abi.encodeCall(IERC4626.convertToAssets, (1e18)), 100, 50);

        basilisk.setConfig(
            address(asset), Meter.Config({floor: 0, limitBps: 1_000, window: 1 days, delay: 1 days})
        );
        basilisk.setProtected(address(vault), true);
        basilisk.addGaze(address(asset), address(sharePrice));
        basilisk.seal();
        basilisk.transferOwnership(owner); // the multisig still has to call acceptOwnership
        vm.stopBroadcast();
    }
}
