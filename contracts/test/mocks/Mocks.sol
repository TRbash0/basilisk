// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {GuardedVault} from "../../src/examples/GuardedVault.sol";
import {IBasilisk} from "../../src/interfaces/IBasilisk.sol";
import {IGaze} from "../../src/interfaces/IGaze.sol";

contract MockToken is ERC20("Mock", "MOCK") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Burns 1% of every transfer.
contract FeeToken is MockToken {
    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) return super._update(from, to, value);
        super._update(from, address(0), value / 100);
        super._update(from, to, value - value / 100);
    }
}

/// @dev Refuses transfers to blocked accounts, like the large stablecoins do.
contract BlocklistToken is MockToken {
    mapping(address => bool) public blocked;

    function setBlocked(address who, bool yes) external {
        blocked[who] = yes;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[to], "blocked");
        super._update(from, to, value);
    }
}

/// @dev `leak` stands in for any accounting bug that hands out shares for nothing. Basilisk does not need to
/// know which bug it is; it only sees the exit.
contract LeakyPlainVault is ERC4626 {
    constructor(IERC20 asset_) ERC20("Plain", "PLN") ERC4626(asset_) {}

    function leak(uint256 shares) external {
        _mint(msg.sender, shares);
    }
}

contract LeakyGuardedVault is GuardedVault {
    constructor(IERC20 asset_, IBasilisk basilisk_) GuardedVault(asset_, basilisk_, "Guarded", "GRD") {}

    function leak(uint256 shares) external {
        _mint(msg.sender, shares);
    }
}

contract SwitchGaze is IGaze {
    bool public ok = true;

    function set(bool ok_) external {
        ok = ok_;
    }

    function clear(address, address, uint256) external view returns (bool) {
        return ok;
    }
}

contract RevertingGaze is IGaze {
    function clear(address, address, uint256) external pure returns (bool) {
        revert("no");
    }
}

contract GasBurningGaze is IGaze {
    function clear(address, address, uint256) external pure returns (bool) {
        while (true) {}
        return true;
    }
}

/// @dev Healthy, but needs nearly the whole gas allowance.
contract HungryGaze is IGaze {
    function clear(address, address, uint256) external view returns (bool) {
        uint256 start = gasleft();
        while (start - gasleft() < 95_000) {}
        return true;
    }
}

contract ReturnBombGaze {
    fallback() external {
        assembly {
            revert(0, 1000000)
        }
    }
}

contract GarbageGaze {
    fallback() external {
        assembly {
            mstore(0, 2)
            return(0, 32)
        }
    }
}

contract SilentGaze {
    fallback() external {}
}

interface IBorrower {
    function onLoan(uint256 amount) external;
}

contract FlashLender {
    IERC20 public immutable token;

    constructor(IERC20 token_) {
        token = token_;
    }

    function loan(uint256 amount) external {
        uint256 before = token.balanceOf(address(this));
        token.transfer(msg.sender, amount);
        IBorrower(msg.sender).onLoan(amount);
        require(token.balanceOf(address(this)) >= before, "loan not repaid");
    }
}

contract MockFeed {
    uint8 public immutable decimals;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        set(answer_, block.timestamp);
    }

    function set(int256 answer_, uint256 updatedAt_) public {
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}
