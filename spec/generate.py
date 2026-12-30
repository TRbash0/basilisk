"""Writes vectors.json: random and hand-picked histories with the expected state after every step.

    python spec/generate.py            write the file
    python spec/generate.py --check    fail if the file does not match the model
"""

import json
import random
import sys
from pathlib import Path

import meter
from meter import Config, State

OUT = Path(__file__).with_name("vectors.json")
COLUMNS = ["op", "time", "amount", "calm", "instant", "level", "anchor", "tracked"]
ADVANCE, INFLOW, OUTFLOW, RESTORE, RECONFIGURE, SETTLE = range(6)
START = 1_800_000_000
DAY = 86_400


def run(name, configs, steps):
    """steps: (op, seconds since the previous step, amount, calm). For RECONFIGURE, amount is a config index."""
    cfg = configs[0]
    s = State(level=cfg.floor, anchor=0, tracked=0, updated_at=START)
    now, rows = START, []
    for op, wait, amount, calm in steps:
        now += wait
        instant = 0
        if op == ADVANCE:
            meter.advance(s, cfg, now)
        elif op == INFLOW:
            meter.inflow(s, cfg, now, amount)
        elif op == OUTFLOW:
            instant = meter.outflow(s, cfg, now, amount, calm)
        elif op == RESTORE:
            meter.restore(s, cfg, now, amount)
        elif op == RECONFIGURE:
            meter.reconfigure(s, cfg, configs[amount], now)
            cfg = configs[amount]
        elif op == SETTLE:
            meter.settle(s, cfg)
        rows += [op, now, amount, int(calm), instant, s.level, s.anchor, s.tracked]
    return {
        "name": name,
        "start": START,
        # Strings, because JSON numbers lose precision above 2^53 in some languages.
        "configs": [[str(c.floor), str(c.limit_bps), str(c.window)] for c in configs],
        "steps": [str(x) for x in rows],
    }


def hand_picked():
    e18 = 10**18
    base = Config(floor=0, limit_bps=1_000, window=DAY)
    small = Config(floor=50, limit_bps=1_000, window=DAY)
    yield run("a round trip in one transaction leaves the level alone", [base],
              [(INFLOW, 0, 10_000 * e18, True), (ADVANCE, DAY, 0, True), (INFLOW, 0, 90_000 * e18, True),
               (OUTFLOW, 0, 90_000 * e18, True), (OUTFLOW, 0, 5_000 * e18, True)])
    yield run("a deposit does not raise the limit of the next transaction", [base],
              [(INFLOW, 0, 10_000 * e18, True), (ADVANCE, DAY, 0, True), (INFLOW, 0, 90_000 * e18, True),
               (SETTLE, 0, 0, True), (OUTFLOW, 0, 10**24, True)])
    yield run("suspicion does not use the level", [base],
              [(INFLOW, 0, 1_000, True), (ADVANCE, DAY, 0, True), (OUTFLOW, 0, 500, False),
               (OUTFLOW, 0, 500, True)])
    yield run("outflow above tracked saturates", [small],
              [(INFLOW, 0, 10, True), (OUTFLOW, 5, 25, True), (OUTFLOW, DAY, 100, True), (RESTORE, 7, 100, True)])
    yield run("dust closes the gap only when the wait is long enough", [base],
              [(INFLOW, 0, 7_199, True), (ADVANCE, 12, 0, True), (ADVANCE, DAY, 0, True)])
    yield run("tightening cuts the level in the same second", [base, Config(0, 100, 2 * DAY), base],
              [(INFLOW, 0, 10_000, True), (ADVANCE, DAY, 0, True), (RECONFIGURE, 0, 1, True),
               (OUTFLOW, 0, 5_000, True), (RECONFIGURE, 3_600, 2, True), (OUTFLOW, 0, 5_000, True)])
    big = (1 << 127) - 1
    yield run("largest supported amounts", [Config(big, 10_000, 30 * DAY)],
              [(INFLOW, 0, big, True), (ADVANCE, 30 * DAY - 1, 0, True), (OUTFLOW, 1, big, True)])


def random_history(rng, index):
    scale = 10 ** rng.choice([0, 2, 6, 18, 27])
    configs = [
        Config(rng.choice([0, 0, rng.randrange(1, 1_000) * scale]), rng.choice([0, 1, 50, 1_000, 3_333, 10_000]),
               rng.choice([3_600, DAY, 7 * DAY, 30 * DAY]))
        for _ in range(3)
    ]
    steps = []
    for _ in range(50):
        op = rng.choices([ADVANCE, INFLOW, OUTFLOW, RESTORE, RECONFIGURE], [2, 4, 6, 1, 1])[0]
        wait = rng.choice([0, 0, 1, 12, rng.randrange(1, 7_200), rng.randrange(1, 40 * DAY)])
        if op == ADVANCE and wait == 0:
            op = SETTLE  # nothing would happen otherwise
        amount = rng.randrange(3) if op == RECONFIGURE else rng.randrange(0, 5_000) * scale + rng.randrange(1_000)
        steps.append((op, wait, amount, rng.random() < 0.85))
    return run(f"random {index}", configs, steps)


def build():
    rng = random.Random(7265)
    cases = list(hand_picked()) + [random_history(rng, i) for i in range(48)]
    return json.dumps({"columns": COLUMNS, "cases": cases}, indent=1) + "\n"


if __name__ == "__main__":
    text = build()
    if "--check" in sys.argv:
        if OUT.read_text(encoding="utf-8") != text:
            sys.exit("vectors.json does not match the model; run python spec/generate.py")
        print("vectors.json is up to date")
    else:
        OUT.write_text(text, encoding="utf-8", newline="\n")
        print(f"wrote {OUT.name}: {len(json.loads(text)['cases'])} histories")
