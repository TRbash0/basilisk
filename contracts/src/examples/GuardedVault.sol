// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {BasiliskGuarded} from "../BasiliskGuarded.sol";
import {IBasilisk} from "../interfaces/IBasilisk.sol";

/// @title GuardedVault
/// @notice An ERC-4626 vault whose withdrawals pass through Basilisk.
/// @dev One deviation from ERC-4626: the receiver gets the instant part from the vault and the rest later from
/// Basilisk. An integrator that needs the full amount in the same transaction should check `quote` first.
contract GuardedVault is ERC4626, BasiliskGuarded, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    constructor(IERC20 asset_, IBasilisk basilisk_, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC4626(asset_)
        BasiliskGuarded(basilisk_)
    {}

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        super._deposit(caller, receiver, assets, shares);
        _guardInflow(IERC20(asset()), assets);
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (caller != owner) _spendAllowance(owner, caller, shares);
        uint256 instant = _guardOutflow(IERC20(asset()), receiver, assets);
        _burn(owner, shares);
        if (instant != 0) IERC20(asset()).safeTransfer(receiver, instant);
        emit Withdraw(caller, receiver, owner, assets, shares);
    }
}
