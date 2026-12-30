// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

import {Basilisk} from "../src/Basilisk.sol";
import {Meter} from "../src/Meter.sol";
import {BaseTest} from "./Base.t.sol";
import {LeakyGuardedVault, MockToken, SwitchGaze} from "./mocks/Mocks.sol";

/// @dev Acts as honest users, a thief with free shares, both key holders, and the clock.
contract Handler is CommonBase, StdCheats, StdUtils {
    MockToken private immutable token;
    Basilisk private immutable basilisk;
    LeakyGuardedVault private immutable vault;
    SwitchGaze private immutable gaze;
    address private immutable owner;
    address private immutable guardian;
    address[] public actors;

    // What the design promises, tracked from outside the contract.
    uint256 public instantOut;
    uint256 public allowance_; // starting level + inflows + one bucket per window of time
    uint256 public largestCap;
    uint256 public paidToRecipients;
    uint256 public returnedToVault;
    uint256 public totalQuarantined;
    mapping(uint256 id => uint256) public openedAt;
    mapping(uint256 id => uint256) public paidAt;

    constructor(
        MockToken t,
        Basilisk b,
        LeakyGuardedVault v,
        SwitchGaze g,
        address owner_,
        address guardian_
    ) {
        (token, basilisk, vault, gaze, owner, guardian) = (t, b, v, g, owner_, guardian_);
        actors = [makeAddr("alice"), makeAddr("bob"), makeAddr("mallory")];
        largestCap = _cap();
        allowance_ = largestCap;
    }

    function deposit(uint256 who, uint256 amount) external {
        address a = actors[who % 3];
        amount = bound(amount, 1, 50_000e18);
        token.mint(a, amount);
        vm.startPrank(a);
        token.approve(address(vault), amount);
        vault.deposit(amount, a);
        vm.stopPrank();
        allowance_ += amount;
        _noteCap();
    }

    function withdraw(uint256 who, uint256 amount) external {
        _exit(actors[who % 3], amount);
    }

    function steal(uint256 shares, uint256 amount) external {
        vm.prank(actors[2]);
        vault.leak(bound(shares, 1, 1e30));
        _exit(actors[2], amount);
    }

    function wait(uint256 time) external {
        time = bound(time, 1, 36 hours);
        // The limit may grow while time passes, up to what the full balance would allow.
        uint256 cap = uint256(basilisk.meterOf(address(token)).tracked) / 10;
        if (cap > largestCap) largestCap = cap;
        allowance_ += largestCap * time / 1 days + 1;
        skip(time);
    }

    function release(uint256 id) external {
        id = _pick(id);
        if (id == 0) return;
        Basilisk.Claim memory c = basilisk.claimOf(id);
        if (!_open(c) || block.timestamp < c.releaseAt) return;
        uint256 before = token.balanceOf(c.to);
        basilisk.release(id);
        require(token.balanceOf(c.to) - before == c.amount, "recipient was not paid in full");
        paidToRecipients += c.amount;
        paidAt[id] = block.timestamp;
    }

    function hold(uint256 id) external {
        id = _pick(id);
        if (id == 0) return;
        Basilisk.Claim memory c = basilisk.claimOf(id);
        if (c.status != Basilisk.Status.Pending || block.timestamp >= c.releaseAt) return;
        vm.prank(guardian);
        basilisk.hold(id);
    }

    function unhold(uint256 id) external {
        id = _pick(id);
        if (id == 0 || basilisk.claimOf(id).status != Basilisk.Status.Held) return;
        vm.prank(guardian);
        basilisk.unhold(id);
    }

    function clawback(uint256 id) external {
        id = _pick(id);
        if (id == 0) return;
        Basilisk.Claim memory c = basilisk.claimOf(id);
        if (c.status != Basilisk.Status.Held || block.timestamp >= c.releaseAt) return;
        uint256 before = token.balanceOf(address(vault));
        vm.prank(owner);
        basilisk.clawback(id);
        require(token.balanceOf(address(vault)) - before == c.amount, "the source was not repaid in full");
        returnedToVault += c.amount;
    }

    function freeze() external {
        if (block.timestamp < basilisk.nextFreezeAt()) return;
        vm.prank(guardian);
        basilisk.freeze();
    }

    /// A hostile owner can tighten at once, as far as the contract allows.
    function tighten(uint256 limitBps, uint256 window, uint256 delay) external {
        Meter.Config memory c = basilisk.configOf(address(token));
        // Seldom, or every run ends with the strictest limits after a few calls.
        if (limitBps % 8 != 0) return;
        c.limitBps = uint16(bound(limitBps, c.limitBps / 2, c.limitBps));
        c.window = uint32(bound(window, c.window, basilisk.MAX_WINDOW()));
        c.delay = uint32(bound(delay, c.delay, basilisk.MAX_DELAY()));
        vm.prank(owner);
        basilisk.setConfig(address(token), c);
    }

    function setGaze(bool ok) external {
        gaze.set(ok);
    }

    function _exit(address a, uint256 amount) private {
        uint256 most = vault.maxWithdraw(a);
        if (most == 0) return;
        amount = bound(amount, 1, most);
        uint256 before = token.balanceOf(a);
        uint256 claims = basilisk.claimCount();
        vm.prank(a);
        vault.withdraw(amount, a, a);

        uint256 instant = token.balanceOf(a) - before;
        instantOut += instant;
        if (basilisk.claimCount() > claims) {
            uint256 id = basilisk.claimCount();
            openedAt[id] = block.timestamp;
            uint256 delayed = basilisk.claimOf(id).amount;
            totalQuarantined += delayed;
            require(instant + delayed == amount, "an exit was not honoured in full");
        } else {
            require(instant == amount, "an exit was not honoured in full");
        }
    }

    function _pick(uint256 id) private view returns (uint256) {
        uint256 n = basilisk.claimCount();
        return n == 0 ? 0 : id % n + 1;
    }

    function _open(Basilisk.Claim memory c) private pure returns (bool) {
        return c.status == Basilisk.Status.Pending || c.status == Basilisk.Status.Held;
    }

    function _cap() private view returns (uint256) {
        return Meter.capacity(basilisk.configOf(address(token)), basilisk.meterOf(address(token)).anchor);
    }

    function _noteCap() private {
        uint256 cap = _cap();
        if (cap > largestCap) largestCap = cap;
    }
}

contract InvariantTest is BaseTest {
    Handler private handler;

    function setUp() public override {
        super.setUp();
        SwitchGaze gaze = new SwitchGaze();
        _addGaze(address(gaze));
        // Settle the first day, so that the meter starts full.
        vm.prank(address(vault));
        basilisk.onInflow(address(token), 0);
        handler = new Handler(token, basilisk, vault, gaze, owner, guardian);
        targetContract(address(handler));
    }

    /// 0. Not written as a function: `fail_on_revert` is on, so every random withdrawal also proves that an exit
    ///    is never refused, whatever the gaze, the guardian and the owner did before.
    /// 1. What leaves at once is bounded, whatever the thief and the users do.
    function invariant_instantOutflowIsBounded() public view {
        assertLe(handler.instantOut(), handler.allowance_());
    }

    /// 2. Basilisk holds exactly what the open claims are worth.
    function invariant_everyClaimIsFunded() public view {
        uint256 open;
        for (uint256 id = 1; id <= basilisk.claimCount(); ++id) {
            Basilisk.Claim memory c = basilisk.claimOf(id);
            if (c.status == Basilisk.Status.Pending || c.status == Basilisk.Status.Held) open += c.amount;
        }
        assertEq(basilisk.quarantined(address(token)), open);
        assertEq(token.balanceOf(address(basilisk)), open);
    }

    /// 3. Quarantined money goes to its recipient or back to the vault. There is no third way out.
    function invariant_noThirdDestination() public view {
        assertEq(
            handler.totalQuarantined(),
            handler.paidToRecipients() + handler.returnedToVault() + basilisk.quarantined(address(token))
        );
    }

    /// 4. No claim can be stretched beyond the longest delay plus one hold.
    function invariant_theWaitHasAnUpperEnd() public view {
        uint256 longest = basilisk.MAX_DELAY() + basilisk.HOLD_TIME();
        for (uint256 id = 1; id <= basilisk.claimCount(); ++id) {
            assertLe(basilisk.claimOf(id).releaseAt, handler.openedAt(id) + longest);
        }
    }

    /// 5. The slow balance never runs ahead of the real one, and no transaction finds more than one full bucket.
    function invariant_anchorStaysBelowTracked() public view {
        Meter.State memory s = basilisk.meterOf(address(token));
        assertLe(s.anchor, s.tracked);
        assertLe(s.tracked, token.balanceOf(address(vault)));
        assertLe(s.level, Meter.capacity(basilisk.configOf(address(token)), s.anchor));
    }
}
