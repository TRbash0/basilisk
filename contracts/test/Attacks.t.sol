// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Basilisk} from "../src/Basilisk.sol";
import {Meter} from "../src/Meter.sol";
import {BaseTest} from "./Base.t.sol";
import {FlashLender, IBorrower, LeakyGuardedVault, LeakyPlainVault} from "./mocks/Mocks.sol";

/// @dev Borrows, deposits, uses the bug, leaves with everything it can, repays. One transaction.
contract FlashAttacker is IBorrower {
    IERC20 private immutable token;
    LeakyGuardedVault private immutable vault;
    FlashLender private immutable lender;
    bool private immutable useTheBug;

    constructor(IERC20 token_, LeakyGuardedVault vault_, FlashLender lender_, bool useTheBug_) {
        (token, vault, lender, useTheBug) = (token_, vault_, lender_, useTheBug_);
    }

    function run(uint256 amount) external {
        lender.loan(amount);
    }

    function onLoan(uint256 amount) external {
        token.approve(address(vault), amount);
        vault.deposit(amount, address(this));
        if (useTheBug) vault.leak(1e36);
        vault.redeem(vault.balanceOf(address(this)), address(this), address(this));
        token.transfer(address(lender), amount);
    }
}

/// @dev Each test is a theft from the same vault: 10,000 tokens, limit 10% per day, one day of delay.
contract AttackTest is BaseTest {
    uint256 private constant DUST = 1e9; // the free shares dilute, but never fully own, the vault

    /// Baseline: the same bug in a vault without Basilisk.
    function test_drain_withoutBasilisk_losesEverything() public {
        LeakyPlainVault plain = new LeakyPlainVault(token);
        token.mint(alice, TVL);
        vm.startPrank(alice);
        token.approve(address(plain), TVL);
        plain.deposit(TVL, alice);
        vm.stopPrank();

        vm.startPrank(mallory);
        plain.leak(1e36);
        plain.redeem(1e36, mallory, mallory);
        assertApproxEqAbs(token.balanceOf(mallory), TVL, DUST);
    }

    function test_drain_takesTenPercentAndTheRestIsStillThere() public {
        _drain();
        assertEq(token.balanceOf(mallory), BURST);
        assertApproxEqAbs(basilisk.claimOf(1).amount, 9_000e18, DUST);
    }

    /// The guardian and the owner react within the delay: 90% returns to the depositors.
    function test_drain_withAReactionTheRestComesBack() public {
        _drain();
        skip(20 hours);
        vm.prank(guardian);
        basilisk.hold(1);
        skip(2 days);
        vm.prank(owner);
        basilisk.clawback(1);

        assertEq(token.balanceOf(mallory), BURST);
        assertApproxEqAbs(vault.maxWithdraw(alice), 9_000e18, DUST);
    }

    /// Nobody reacts: Basilisk buys time, it does not replace people.
    function test_drain_withoutAReactionTheThiefIsPaidAfterTheDelay() public {
        _drain();
        skip(1 days);
        basilisk.release(1);
        assertApproxEqAbs(token.balanceOf(mallory), TVL, DUST);
    }

    function test_flashLoan_isBoundedByTheSameLimit() public {
        FlashLender lender = new FlashLender(token);
        token.mint(address(lender), 1_000_000e18);
        FlashAttacker attacker = new FlashAttacker(token, vault, lender, true);
        attacker.run(500_000e18);
        assertEq(token.balanceOf(address(attacker)), BURST);
    }

    /// Using up the limit makes everybody else wait. Borrowed money cannot do that. Money of one's own can, for
    /// little more than gas: put in as much as the limit, take it out again, and repeat that every hour.
    /// forge-config: default.isolate = true
    function test_usingUpTheLimit_costsTheOthersTimeNotMoney() public {
        uint256 start = vm.snapshotState();
        FlashLender lender = new FlashLender(token);
        token.mint(address(lender), 1_000_000e18);
        FlashAttacker griefer = new FlashAttacker(token, vault, lender, false);
        token.mint(address(griefer), 1); // the vault rounds one unit in its own favour
        griefer.run(500_000e18);
        assertEq(_withdraw(alice, BURST), BURST);
        vm.revertToState(start);

        for (uint256 i; i < 48; ++i) {
            _deposit(bob, BURST);
            assertEq(_withdraw(bob, BURST), BURST, "bob never has to wait");
            skip(1 hours);
            (uint256 left,) = basilisk.quote(address(token), alice, type(uint128).max);
            assertLt(left, BURST / 20, "less than a twentieth of the limit is left for the others");
        }
        assertLt(_withdraw(alice, 500e18), BURST / 20);
        skip(1 days);
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 500e18);
    }

    /// Nine times the vault is deposited right before the theft, in the same second: the limit still follows the
    /// old balance. That also holds when the deposit belongs to somebody else and the thief waited for it.
    /// forge-config: default.isolate = true
    function test_inflateThenDrain_doesNotRaiseTheLoss() public {
        _deposit(bob, 90_000e18);
        _drain();
        assertEq(token.balanceOf(mallory), BURST);
    }

    /// Wait until the deposit counts as normal balance, then steal with a second account. More can leave at
    /// once now, but the loss is shared by all shares, and nine tenths of them belong to the attacker.
    function test_patientInflation_doesNotHurtHonestDepositorsMore() public {
        address accomplice = makeAddr("accomplice");
        _deposit(accomplice, 90_000e18);
        skip(1 days);
        _drain();
        assertEq(token.balanceOf(mallory), 10_000e18);
        vm.prank(guardian);
        basilisk.hold(1);
        vm.prank(owner);
        basilisk.clawback(1);

        assertApproxEqAbs(vault.maxWithdraw(alice), 9_000e18, DUST, "alice still loses a tenth, not more");
        uint256 attackerTotal = token.balanceOf(mallory) + vault.maxWithdraw(accomplice);
        assertApproxEqAbs(attackerTotal, 90_000e18 + BURST, DUST, "and that tenth is all the attacker gains");
    }

    /// Take only what is instant, once an hour, for a day: a full bucket plus one refill is the most there is.
    function test_slowDrain_isLimitedPerWindow() public {
        vm.startPrank(mallory);
        vault.leak(1e36);
        for (uint256 i; i <= 24; ++i) {
            (uint256 instant,) = basilisk.quote(address(token), mallory, vault.maxWithdraw(mallory));
            vault.withdraw(instant, mallory, mallory);
            skip(1 hours);
        }
        vm.stopPrank();
        assertEq(basilisk.claimCount(), 0);
        assertLe(token.balanceOf(mallory), 2 * BURST);
        emit log_named_decimal_uint("slow drain, first 24 hours", token.balanceOf(mallory), 18);
    }

    /// A stolen guardian key can only cost time, and the cost has an upper end.
    function test_stolenGuardianKey_canOnlyDelay() public {
        vm.prank(guardian);
        basilisk.freeze();
        assertEq(_withdraw(alice, 500e18), 0);
        vm.startPrank(guardian);
        basilisk.hold(1);
        vm.expectRevert();
        basilisk.clawback(1);
        vm.stopPrank();

        skip(1 days + 3 days);
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 500e18);
    }

    /// A stolen owner key cannot remove the limit without two days of public notice, and cannot touch claims.
    function test_stolenOwnerKey_cannotOpenTheGate() public {
        _withdraw(alice, 3_000e18);
        Meter.Config memory open =
            Meter.Config({floor: type(uint128).max, limitBps: 10_000, window: 1 hours, delay: 1 hours});
        vm.startPrank(owner);
        basilisk.setConfig(address(token), open);
        basilisk.setGuardian(mallory);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.NotHeld.selector, 1));
        basilisk.clawback(1);
        vm.stopPrank();
        _drain();
        assertEq(token.balanceOf(mallory), 0, "alice used today's limit, so nothing is left for the thief");

        // The guardian sees the announcement and cancels it.
        vm.prank(guardian);
        basilisk.cancelChange(keccak256(abi.encodeCall(Basilisk.setConfig, (address(token), open))));
        skip(2 days);
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 3_000e18);
        assertEq(basilisk.configOf(address(token)).limitBps, 1_000);
    }

    function _drain() private {
        vm.startPrank(mallory);
        vault.leak(1e36);
        vault.redeem(vault.balanceOf(mallory), mallory, mallory);
        vm.stopPrank();
    }
}
