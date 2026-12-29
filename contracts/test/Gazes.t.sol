// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {Basilisk} from "../src/Basilisk.sol";
import {DriftGaze} from "../src/gazes/DriftGaze.sol";
import {FeedGaze, IPriceFeed} from "../src/gazes/FeedGaze.sol";
import {SolvencyGaze} from "../src/gazes/SolvencyGaze.sol";
import {BaseTest} from "./Base.t.sol";
import {
    GarbageGaze,
    GasBurningGaze,
    HungryGaze,
    MockFeed,
    ReturnBombGaze,
    RevertingGaze,
    SilentGaze,
    SwitchGaze
} from "./mocks/Mocks.sol";

contract GazeTest is BaseTest {
    function test_suspicion_delaysTheWholeExitAndKeepsTheLimit() public {
        SwitchGaze gaze = new SwitchGaze();
        _addGaze(address(gaze));
        gaze.set(false);
        assertEq(_withdraw(alice, 100e18), 0);
        gaze.set(true);
        // 9,900 tokens are left. The delayed 100 did not use the limit.
        assertEq(_withdraw(alice, BURST), BURST);
    }

    function test_aBrokenGazeOnlyDelays() public {
        address[5] memory broken = [
            address(new RevertingGaze()),
            address(new GasBurningGaze()),
            address(new ReturnBombGaze()),
            address(new GarbageGaze()),
            address(new SilentGaze())
        ];
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < broken.length; ++i) {
            vm.revertToState(snapshot);
            _addGaze(broken[i]);
            uint256 gasBefore = gasleft();
            assertEq(_withdraw(alice, 100e18), 0);
            assertLt(gasBefore - gasleft(), 600_000, "the damage in gas is bounded");
            skip(1 days);
            basilisk.release(1);
            assertEq(token.balanceOf(alice), 100e18);
        }
    }

    /// @dev Whatever gas limit the caller picks, a healthy exit is instant or the transaction fails. It must not
    /// be delayed because the gaze ran out of gas. This gaze needs almost all it can get, the worst case.
    function test_lowGas_neverTurnsIntoAQuietDelay() public {
        _addGaze(address(new HungryGaze()));
        uint256 worked;
        for (uint256 gasLimit = 60_000; gasLimit < 260_000; gasLimit += 500) {
            uint256 snapshot = vm.snapshotState();
            vm.prank(alice);
            try vault.withdraw{gas: gasLimit}(100e18, alice, alice) {
                assertEq(basilisk.claimCount(), 0, "delayed by low gas");
                ++worked;
            } catch {}
            vm.revertToState(snapshot);
        }
        assertGt(worked, 0);
        assertLt(worked, 400);
    }

    function test_drift_letsYieldThroughAndCatchesAJump() public {
        _addGaze(address(_sharePriceGaze()));

        token.mint(address(vault), 50e18); // 0.5% yield
        assertEq(_withdraw(alice, 100e18), 100e18);

        token.mint(address(vault), 2_000e18); // a donation that moves the price by a fifth
        assertEq(_withdraw(alice, 100e18), 0);
    }

    function test_drift_aFalseAlarmEndsByItself() public {
        DriftGaze gaze = _sharePriceGaze();
        _addGaze(address(gaze));
        token.mint(address(vault), 1_000e18); // +10%, honest this time
        assertEq(_withdraw(alice, 1e18), 0);

        vm.expectRevert(DriftGaze.TooSoon.selector);
        gaze.poke();
        skip(1 days);
        vm.expectRevert(); // still out of tolerance, so nobody can poke the new price in yet
        gaze.poke();

        skip(18 days); // 1% + 19 days x 0.5% = 10.5%
        gaze.poke();
        assertEq(_withdraw(alice, 1e18), 1e18);
    }

    function test_drift_refusesAnUnreadableTarget() public {
        vm.expectRevert(DriftGaze.UnreadableValue.selector);
        new DriftGaze(alice, hex"00", 100, 50);
    }

    function test_solvency() public {
        SolvencyGaze gaze = new SolvencyGaze(
            address(token),
            abi.encodeCall(IERC20.balanceOf, (address(vault))),
            address(vault),
            abi.encodeCall(IERC4626.totalAssets, ()),
            9_990
        );
        _addGaze(address(gaze));
        assertEq(_withdraw(alice, 100e18), 100e18);

        vm.mockCall(address(vault), abi.encodeCall(IERC4626.totalAssets, ()), abi.encode(20_000e18));
        assertFalse(gaze.clear(address(token), alice, 1));
        (uint256 instant,) = basilisk.quote(address(token), alice, 1e18);
        assertEq(instant, 0);
    }

    function test_feed_freshnessAndSpread() public {
        MockFeed main = new MockFeed(8, 2_000e8);
        MockFeed other = new MockFeed(18, 2_010e18);
        FeedGaze gaze = new FeedGaze(IPriceFeed(address(main)), IPriceFeed(address(other)), 1 hours, 100);
        assertTrue(gaze.clear(address(0), alice, 0));

        main.set(1_900e8, block.timestamp); // 5% apart
        assertFalse(gaze.clear(address(0), alice, 0));
        main.set(0, block.timestamp);
        assertFalse(gaze.clear(address(0), alice, 0));
        main.set(2_000e8, block.timestamp + 1);
        assertFalse(gaze.clear(address(0), alice, 0));
        main.set(2_000e8, block.timestamp);
        skip(1 hours + 1);
        assertFalse(gaze.clear(address(0), alice, 0));
    }

    function test_feed_withoutASecondSource() public {
        MockFeed main = new MockFeed(8, 2_000e8);
        FeedGaze gaze = new FeedGaze(IPriceFeed(address(main)), IPriceFeed(address(0)), 1 hours, 0);
        assertTrue(gaze.clear(address(0), alice, 0));
        skip(2 hours);
        assertFalse(gaze.clear(address(0), alice, 0));
    }

    function _sharePriceGaze() private returns (DriftGaze) {
        return new DriftGaze(address(vault), abi.encodeCall(IERC4626.convertToAssets, (1e18)), 100, 50);
    }
}
