// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Basilisk} from "../src/Basilisk.sol";
import {Meter} from "../src/Meter.sol";
import {BaseTest} from "./Base.t.sol";
import {BlocklistToken, FeeToken, LeakyGuardedVault, MockToken, SwitchGaze} from "./mocks/Mocks.sol";

contract ExitTest is BaseTest {
    function test_withinTheLimit_isInstant() public {
        assertEq(_withdraw(alice, BURST), BURST);
        assertEq(basilisk.claimCount(), 0);
    }

    function test_aboveTheLimit_onlyTheExcessWaits() public {
        assertEq(_withdraw(alice, 3_000e18), BURST);

        Basilisk.Claim memory c = basilisk.claimOf(1);
        assertEq(c.to, alice);
        assertEq(c.source, address(vault));
        assertEq(c.amount, 2_000e18);
        assertEq(c.releaseAt, block.timestamp + 1 days);
        assertEq(token.allowance(address(vault), address(basilisk)), 0, "no allowance is left behind");

        vm.expectRevert(abi.encodeWithSelector(Basilisk.TooEarly.selector, c.releaseAt));
        basilisk.release(1);

        deal(address(token), address(vault), 0); // what happens to the vault now does not reach the claim
        vm.warp(c.releaseAt);
        vm.prank(bob); // anyone may trigger it
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 3_000e18);

        vm.expectRevert(abi.encodeWithSelector(Basilisk.NotOpen.selector, 1));
        basilisk.release(1);
    }

    function test_quoteMatchesWhatHappens() public {
        (uint256 instant, uint256 delayed) = basilisk.quote(address(token), alice, 3_000e18);
        assertEq(instant, _withdraw(alice, 3_000e18));
        assertEq(delayed, basilisk.claimOf(1).amount);
    }

    function test_theLimitRefillsWithTime() public {
        _withdraw(alice, BURST);
        skip(12 hours);
        // 9,000 tokens are left, so a full bucket is 900 and half of it has come back.
        assertEq(_withdraw(alice, BURST), 450e18);
    }

    function test_depositAndWithdrawInOneTransaction_doesNotUseTheLimit() public {
        _deposit(bob, 50_000e18);
        assertEq(_withdraw(bob, 50_000e18), 50_000e18);
        assertEq(_withdraw(alice, BURST), BURST, "alice still has the whole limit");
    }

    /// forge-config: default.isolate = true
    function test_aDepositDoesNotRaiseTheLimitAtOnce() public {
        _deposit(bob, 90_000e18);
        (uint256 instant,) = basilisk.quote(address(token), bob, type(uint128).max);
        assertEq(instant, BURST, "the next transaction finds the old limit");
        skip(1);
        (instant,) = basilisk.quote(address(token), bob, type(uint128).max);
        assertApproxEqAbs(instant, BURST, 0.11e18, "and it grows slowly");
    }

    function test_feeOnTransfer_claimIsWhatArrived() public {
        FeeToken fee = new FeeToken();
        LeakyGuardedVault feeVault = _secondVault(fee);
        fee.mint(address(feeVault), 1_000e18);

        vm.startPrank(address(feeVault));
        assertEq(basilisk.onOutflow(address(fee), alice, 100e18), 0);
        fee.approve(address(basilisk), 100e18);
        basilisk.quarantine(address(fee), alice, 100e18);
        vm.stopPrank();

        assertEq(basilisk.claimOf(1).amount, 99e18);
        assertEq(basilisk.quarantined(address(fee)), fee.balanceOf(address(basilisk)));
    }

    function test_redirect_getsAroundABlockedRecipient() public {
        BlocklistToken t = new BlocklistToken();
        LeakyGuardedVault v = _secondVault(t);
        t.mint(address(v), 100e18);
        vm.startPrank(address(v));
        t.approve(address(basilisk), 100e18);
        basilisk.quarantine(address(t), alice, 100e18);
        vm.stopPrank();
        t.setBlocked(alice, true);
        skip(1 days);

        vm.expectRevert("blocked");
        basilisk.release(1);

        vm.prank(mallory);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.redirect(1, mallory);

        vm.startPrank(alice);
        vm.expectRevert(Basilisk.BadRecipient.selector);
        basilisk.redirect(1, address(basilisk));
        basilisk.redirect(1, bob);
        vm.stopPrank();
        basilisk.release(1);
        assertEq(t.balanceOf(bob), 100e18);
    }

    function test_onlyProtectedContractsMayReport() public {
        vm.startPrank(mallory);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.onInflow(address(token), 1);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.onOutflow(address(token), mallory, 1);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.quarantine(address(token), mallory, 1);
    }

    function test_unknownAsset_isLoud() public {
        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(Basilisk.AssetNotConfigured.selector, address(1)));
        basilisk.onOutflow(address(1), alice, 1);
    }

    /// @dev A second vault for another token, protected through the normal two-step change.
    function _secondVault(MockToken t) private returns (LeakyGuardedVault v) {
        v = new LeakyGuardedVault(t, basilisk);
        vm.startPrank(owner);
        basilisk.setConfig(address(t), _config());
        basilisk.setProtected(address(v), true);
        skip(2 days);
        basilisk.setProtected(address(v), true);
        vm.stopPrank();
    }
}

contract GuardianTest is BaseTest {
    function test_freeze_delaysExitsButDoesNotStopThem() public {
        vm.prank(guardian);
        basilisk.freeze();
        assertEq(_withdraw(alice, 100e18), 0);
        skip(1 days);
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 100e18);
    }

    function test_freeze_endsByItselfAndNeedsACooldown() public {
        vm.startPrank(guardian);
        basilisk.freeze();
        skip(1 days);
        assertFalse(basilisk.isFrozen());
        vm.expectRevert(abi.encodeWithSelector(Basilisk.TooEarly.selector, block.timestamp + 3 days));
        basilisk.freeze();
        skip(3 days);
        basilisk.freeze();
        vm.stopPrank();

        vm.prank(owner);
        basilisk.unfreeze();
        assertFalse(basilisk.isFrozen());
    }

    function test_hold_worksOnce() public {
        _withdraw(alice, 3_000e18);
        uint256 due = basilisk.claimOf(1).releaseAt;
        vm.startPrank(guardian);
        basilisk.hold(1);
        assertEq(basilisk.claimOf(1).releaseAt, due + 3 days);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.NotPending.selector, 1));
        basilisk.hold(1);
        vm.stopPrank();
        vm.warp(due + 3 days);
        basilisk.release(1);
    }

    function test_unhold_restoresTheOriginalDate() public {
        _withdraw(alice, 3_000e18);
        uint256 due = basilisk.claimOf(1).releaseAt;
        vm.startPrank(guardian);
        basilisk.hold(1);
        vm.warp(due);
        basilisk.unhold(1);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.TooLate.selector, due));
        basilisk.hold(1); // a second hold cannot stretch it further
        vm.stopPrank();
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 3_000e18);
    }

    function test_clawback_needsBothKeysAndPaysTheSource() public {
        _withdraw(alice, 3_000e18);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.NotHeld.selector, 1));
        basilisk.clawback(1);

        vm.prank(guardian);
        basilisk.hold(1);
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", guardian));
        basilisk.clawback(1);

        uint256 before = token.balanceOf(address(vault));
        vm.prank(owner);
        basilisk.clawback(1);
        assertEq(token.balanceOf(address(vault)), before + 2_000e18);
        assertEq(basilisk.quarantined(address(token)), 0);
        assertEq(basilisk.meterOf(address(token)).tracked, 9_000e18);
        assertEq(basilisk.meterOf(address(token)).level, 0, "a returned claim does not refill the limit");

        skip(30 days);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.NotOpen.selector, 1));
        basilisk.release(1);
    }

    function test_clawback_isTooLateOnceTheClaimIsDue() public {
        _withdraw(alice, 3_000e18);
        vm.prank(guardian);
        basilisk.hold(1);
        uint256 due = basilisk.claimOf(1).releaseAt;
        vm.warp(due);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.TooLate.selector, due));
        basilisk.clawback(1);
    }

    function test_onlyTheGuardianHolds() public {
        _withdraw(alice, 3_000e18);
        vm.startPrank(owner);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.hold(1);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.unhold(1);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.freeze();
        vm.stopPrank();
        vm.prank(mallory);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.unfreeze();
    }

    function test_oneAddressCannotHoldBothKeys() public {
        vm.expectRevert(Basilisk.GuardianIsOwner.selector);
        new Basilisk(owner, owner);

        vm.prank(owner);
        basilisk.transferOwnership(guardian);
        vm.prank(guardian);
        vm.expectRevert(Basilisk.GuardianIsOwner.selector);
        basilisk.acceptOwnership();

        vm.startPrank(owner);
        basilisk.setGuardian(owner);
        skip(10 days);
        vm.expectRevert(Basilisk.GuardianIsOwner.selector);
        basilisk.setGuardian(owner);
    }
}

contract ChangeTest is BaseTest {
    Meter.Config internal strict = Meter.Config({floor: 0, limitBps: 500, window: 2 days, delay: 3 days});
    Meter.Config internal loose = Meter.Config({floor: 0, limitBps: 10_000, window: 1 days, delay: 1 days});

    function _limit() private view returns (uint256) {
        return basilisk.configOf(address(token)).limitBps;
    }

    function _id(Meter.Config memory cfg) private view returns (bytes32) {
        return keccak256(abi.encodeCall(Basilisk.setConfig, (address(token), cfg)));
    }

    function test_tightening_isImmediate() public {
        vm.prank(owner);
        basilisk.setConfig(address(token), strict);
        assertEq(_limit(), 500);
        assertEq(_withdraw(alice, BURST), 500e18);
    }

    function test_loosening_waitsTwoDays() public {
        vm.startPrank(owner);
        basilisk.setConfig(address(token), loose);
        assertEq(_limit(), 1_000, "only announced");

        skip(2 days - 1);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.TooEarly.selector, block.timestamp + 1));
        basilisk.setConfig(address(token), loose);

        skip(1);
        basilisk.setConfig(address(token), loose);
        assertEq(_limit(), 10_000);
    }

    function test_eachParameterCountsAsLooseningOnItsOwn() public {
        Meter.Config[4] memory cases = [_config(), _config(), _config(), _config()];
        cases[0].floor = 1;
        cases[1].limitBps = 1_001;
        cases[2].window = 1 days - 1;
        cases[3].delay = 1 days - 1;
        vm.startPrank(owner);
        for (uint256 i; i < 4; ++i) {
            basilisk.setConfig(address(token), cases[i]);
            assertEq(abi.encode(basilisk.configOf(address(token))), abi.encode(_config()));
        }
    }

    function test_anUnusedAnnouncementExpires() public {
        vm.startPrank(owner);
        basilisk.setConfig(address(token), loose);
        skip(9 days + 1);
        basilisk.setConfig(address(token), loose);
        assertEq(_limit(), 1_000, "announced again instead of applied");
    }

    function test_theGuardianCanCancelALoosening() public {
        vm.prank(owner);
        basilisk.setConfig(address(token), loose);
        bytes32 id = _id(loose);

        vm.prank(mallory);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.cancelChange(id);
        vm.prank(guardian);
        basilisk.cancelChange(id);

        skip(2 days);
        vm.prank(owner);
        basilisk.setConfig(address(token), loose);
        assertEq(_limit(), 1_000, "the wait starts again");
    }

    function test_theGuardianCannotCancelItsOwnReplacement() public {
        vm.prank(owner);
        basilisk.setGuardian(bob);
        bytes32 id = keccak256(abi.encodeCall(Basilisk.setGuardian, (bob)));
        vm.prank(guardian);
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.cancelChange(id);

        skip(10 days);
        vm.prank(owner);
        basilisk.setGuardian(bob);
        assertEq(basilisk.guardian(), bob);
    }

    /// The worst a stolen owner key can do to people who leave in time: make them wait the longest delay.
    function test_whoeverLeavesAtTheAnnouncementIsPaidBeforeTheGuardianChanges() public {
        Meter.Config memory slow = Meter.Config({floor: 0, limitBps: 0, window: 30 days, delay: 7 days});
        vm.startPrank(owner);
        basilisk.setConfig(address(token), slow);
        basilisk.setGuardian(mallory);
        vm.stopPrank();
        uint256 announced = block.timestamp;

        skip(3 days); // three days to notice, even with the longest delay
        assertEq(_withdraw(alice, 5_000e18), 0);
        vm.warp(announced + 10 days);
        vm.prank(owner);
        basilisk.setGuardian(mallory);
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(Basilisk.TooLate.selector, block.timestamp));
        basilisk.hold(1);
        basilisk.release(1);
        assertEq(token.balanceOf(alice), 5_000e18);
    }

    function test_membershipWaitsInBothDirections() public {
        vm.startPrank(owner);
        basilisk.setProtected(address(vault), false);
        assertTrue(basilisk.isProtected(address(vault)));
        basilisk.setProtected(mallory, true);
        assertFalse(basilisk.isProtected(mallory));
        skip(2 days);
        basilisk.setProtected(mallory, true);
        assertTrue(basilisk.isProtected(mallory));
    }

    /// Not even a stolen owner key can lock people in by removing the vault: it only ends the protection.
    function test_aRemovedContractCanStillPayItsUsers() public {
        _withdraw(alice, 2_000e18);
        vm.startPrank(owner);
        basilisk.setProtected(address(vault), false);
        skip(2 days);
        basilisk.setProtected(address(vault), false);
        vm.stopPrank();

        assertEq(_withdraw(alice, 8_000e18), 8_000e18);
        _deposit(bob, 1e18);
        assertEq(basilisk.meterOf(address(token)).tracked, 8_000e18, "no longer counted");
        basilisk.release(1);
        assertEq(token.balanceOf(alice), TVL, "claims from before are paid as promised");

        vm.prank(address(vault));
        vm.expectRevert(Basilisk.NotAuthorized.selector);
        basilisk.quarantine(address(token), alice, 1);
    }

    function test_gazes_addAtOnceRemoveLater() public {
        SwitchGaze gaze = new SwitchGaze();
        vm.startPrank(owner);
        basilisk.addGaze(address(token), address(gaze));
        vm.expectRevert(abi.encodeWithSelector(Basilisk.BadGaze.selector, address(gaze)));
        basilisk.addGaze(address(token), address(gaze));
        vm.expectRevert(abi.encodeWithSelector(Basilisk.BadGaze.selector, alice));
        basilisk.addGaze(address(token), alice);

        basilisk.removeGaze(address(token), address(gaze));
        assertEq(basilisk.gazesOf(address(token)).length, 1);
        skip(2 days);
        basilisk.removeGaze(address(token), address(gaze));
        assertEq(basilisk.gazesOf(address(token)).length, 0);

        for (uint256 i; i < 4; ++i) {
            basilisk.addGaze(address(token), address(new SwitchGaze()));
        }
        address fifth = address(new SwitchGaze());
        vm.expectRevert(abi.encodeWithSelector(Basilisk.BadGaze.selector, fifth));
        basilisk.addGaze(address(token), fifth);
    }

    function test_badConfigs() public {
        Meter.Config[5] memory bad = [_config(), _config(), _config(), _config(), _config()];
        bad[0].limitBps = 10_001;
        bad[1].window = 1 hours - 1;
        bad[2].window = 30 days + 1;
        bad[3].delay = 1 hours - 1;
        bad[4].delay = 7 days + 1;
        vm.startPrank(owner);
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(Basilisk.BadConfig.selector);
            basilisk.setConfig(address(token), bad[i]);
        }
    }

    function test_setupEndsWithSeal() public {
        vm.startPrank(owner);
        vm.expectRevert(Basilisk.AlreadySealed.selector);
        basilisk.seal();
        vm.expectRevert(Basilisk.AlreadySealed.selector);
        basilisk.seed(address(token), 1);

        Basilisk fresh = new Basilisk(owner, guardian);
        fresh.setConfig(address(token), _config());
        fresh.seed(address(token), 5_000e18);
        (uint256 instant,) = fresh.quote(address(token), alice, TVL);
        assertEq(instant, 500e18, "the existing balance counts from the start");
    }

    function test_configChange_settlesElapsedTimeUnderTheOldRules() public {
        _withdraw(alice, BURST);
        skip(12 hours);
        vm.prank(owner);
        basilisk.setConfig(address(token), strict);
        assertEq(basilisk.meterOf(address(token)).level, 450e18);
        assertEq(basilisk.meterOf(address(token)).updatedAt, block.timestamp);
    }
}
