// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IBasilisk} from "./interfaces/IBasilisk.sol";

/// @title BasiliskGuarded
/// @notice Base contract for a protocol that wants its exits limited.
/// @dev Guard your entry points against reentrancy. `_guardOutflow` moves the delayed part before your own
/// accounting is updated, on purpose: the gazes have to see the books while they still add up.
abstract contract BasiliskGuarded {
    using SafeERC20 for IERC20;

    IBasilisk public immutable basilisk;

    constructor(IBasilisk basilisk_) {
        basilisk = basilisk_;
    }

    /// @dev Call after tokens arrived: deposits, repayments, and also yield, or the meter underestimates you.
    /// Until the transaction ends, what came in can leave again at once. If you have a deposit queue or a
    /// harvest, do not let strangers trigger it.
    function _guardInflow(IERC20 token, uint256 amount) internal {
        basilisk.onInflow(address(token), amount);
    }

    /// @dev Call before you change your accounting. Send the returned amount yourself; the rest is handled.
    function _guardOutflow(IERC20 token, address to, uint256 amount) internal returns (uint256 instant) {
        instant = basilisk.onOutflow(address(token), to, amount);
        uint256 delayed = amount - instant;
        if (delayed != 0) {
            token.forceApprove(address(basilisk), delayed);
            basilisk.quarantine(address(token), to, delayed);
        }
    }
}
