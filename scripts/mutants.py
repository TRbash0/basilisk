"""Puts one deliberate bug at a time into the contracts and checks that the test suite notices.

    python scripts/mutants.py [workers]

Coverage only says that a line ran. This says whether a test would fail if the line were wrong.
"""

import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = "contracts/src/"
METER, CORE, DRIFT = SRC + "Meter.sol", SRC + "Basilisk.sol", SRC + "gazes/DriftGaze.sol"

MUTANTS = [
    ("the level can exceed the capacity", METER, "refilled < cap ? refilled : cap", "refilled"),
    ("the anchor follows deposits at once", METER, "* elapsed / cfg.window);\n        uint256 cap", ");\n        uint256 cap"),
    ("the anchor stays up after an outflow", METER, "if (s.anchor > s.tracked) s.anchor = s.tracked;", ""),
    ("suspicion is ignored", METER, "if (calm) {", "if (calm || true) {"),
    ("an exit does not use the level", METER, "s.level -= uint128(instant);", ""),
    ("a deposit does not count within the transaction", METER,
     "s.level = SafeCast.toUint128(s.level + amount);", ""),
    ("a returned claim refills the level", METER,
     "function restore(State memory s, Config memory cfg, uint256 time, uint256 amount) internal pure {",
     "function restore(State memory s, Config memory cfg, uint256 time, uint256 amount) internal pure {\n"
     "        s.level += uint128(amount);"),
    ("what others deposit can be taken along", METER,
     "if (s.level > cap) (excess, s.level) = (s.level - cap, uint128(cap));", ""),
    ("a claim records what was asked, not what arrived", CORE, "amount: received\n", "amount: uint128(amount)\n"),
    ("a claim can be released early", CORE,
     "if (block.timestamp < c.releaseAt) revert TooEarly(c.releaseAt);", ""),
    ("a claim can be paid twice", CORE, "c.status = Status.Released;", ""),
    ("a hold can be repeated", CORE, "if (c.status != Status.Pending) revert NotPending(id);", ""),
    ("a hold works after the claim is due", CORE,
     "if (c.status != Status.Pending) revert NotPending(id);\n        if (block.timestamp >= c.releaseAt) "
     "revert TooLate(c.releaseAt);", "if (c.status != Status.Pending) revert NotPending(id);"),
    ("the owner claws back without the guardian", CORE,
     "if (c.status != Status.Held) revert NotHeld(id);\n        if (block.timestamp >= c.releaseAt)",
     "if (block.timestamp >= c.releaseAt)"),
    ("a clawback has no deadline", CORE,
     "if (c.status != Status.Held) revert NotHeld(id);\n        if (block.timestamp >= c.releaseAt) "
     "revert TooLate(c.releaseAt);", "if (c.status != Status.Held) revert NotHeld(id);"),
    ("a clawback pays the owner", CORE, "_pay(c.asset, c.source, c.amount);", "_pay(c.asset, owner(), c.amount);"),
    ("anyone can redirect a claim", CORE, "if (msg.sender != c.to) revert NotAuthorized();", ""),
    ("a freeze has no cooldown", CORE, "if (block.timestamp < nextFreezeAt) revert TooEarly(nextFreezeAt);", ""),
    ("a shorter delay counts as stricter", CORE, "                && cfg.delay >= old.delay;", ";"),
    ("a higher floor counts as stricter", CORE, "bool stricter = cfg.floor <= old.floor && ", "bool stricter = "),
    ("announcements never expire", CORE, "readyAt == 0 || block.timestamp > readyAt + CHANGE_GRACE", "readyAt == 0"),
    ("changes apply without the wait", CORE, "if (block.timestamp < readyAt) revert TooEarly(readyAt);", ""),
    ("the guardian can block its own replacement", CORE, "_isDue(GUARDIAN_DELAY, false)", "_isDue(GUARDIAN_DELAY, true)"),
    ("the guardian changes before exits can finish", CORE, "_isDue(GUARDIAN_DELAY, false)", "_isDue(CHANGE_DELAY, false)"),
    ("both keys can end up at one address", CORE,
     "if (newOwner != address(0) && newOwner == guardian) revert GuardianIsOwner();", ""),
    ("removing a contract locks its users in", CORE, "if (m == Membership.Unknown) revert",
     "if (m != Membership.Active) revert"),
    ("a contract that was never added is let through", CORE, "if (m == Membership.Unknown) revert NotAuthorized();", ""),
    ("a gaze can use any amount of gas", CORE, "staticcall(GAZE_GAS, ", "staticcall(gas(), "),
    ("a gaze may answer with garbage", CORE, "eq(mload(0), 1)", "gt(mload(0), 0)"),
    ("a manipulated value can be poked in", DRIFT, "if (!_within(value)) revert OutOfTolerance(value);", ""),
    ("the checkpoint can be moved every block", DRIFT,
     "if (block.timestamp < checkpointAt + 1 days) revert TooSoon();", ""),
]


def test(directory):
    env = {k: v for k, v in os.environ.items() if k != "FOUNDRY_REMAPPINGS"}
    env["FOUNDRY_OPTIMIZER"] = "false"  # compiles faster, and the logic under test is the same
    forge = shutil.which("forge") or str(Path.home() / ".foundry/bin/forge")
    return subprocess.run([forge, "test", "--threads", "1", "--fail-fast"], cwd=directory, env=env, capture_output=True, text=True,
                          encoding="utf-8", errors="replace")


def copy_project(target):
    for name in ["contracts", "spec", "lib/openzeppelin-contracts/contracts", "lib/forge-std/src", "out", "cache"]:
        if (ROOT / name).exists():
            shutil.copytree(ROOT / name, target / name, dirs_exist_ok=True)
    shutil.copy(ROOT / "foundry.toml", target)


def try_mutant(mutant):
    """Works in a temporary copy, so that neither the sources nor the build in this directory change."""
    name, file, old, new = mutant
    with tempfile.TemporaryDirectory(prefix="basilisk-mutant-", ignore_cleanup_errors=True) as tmp:
        target = Path(tmp)
        copy_project(target)
        if file:
            path = target / file
            text = path.read_text(encoding="utf-8")
            if text.count(old) != 1:
                return name, f"NOT APPLIED ({text.count(old)} matches)"
            path.write_text(text.replace(old, new), encoding="utf-8", newline="\n")
        result = test(target)
        if "Compiler run failed" in result.stdout + result.stderr:
            return name, "DOES NOT COMPILE"
        return name, "SURVIVED" if result.returncode == 0 else "caught"


if __name__ == "__main__":
    workers = int(sys.argv[1]) if len(sys.argv) > 1 else 4
    if try_mutant(("no change", None, None, None))[1] != "SURVIVED":
        sys.exit("the test suite must pass before it can be tested")
    print(f"{len(MUTANTS)} mutants, {workers} at a time", flush=True)
    with ThreadPoolExecutor(workers) as pool:
        results = list(pool.map(try_mutant, MUTANTS))
    for name, outcome in results:
        print(f"{outcome:>10}  {name}")
    caught = sum(outcome == "caught" for _, outcome in results)
    print(f"\n{caught} of {len(results)} caught")
    sys.exit(caught != len(results))
