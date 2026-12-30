import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import {
  advance,
  capacity,
  inflow,
  outflow,
  reconfigure,
  restore,
  secondsUntilInstant,
  settle,
  type MeterConfig,
  type MeterState,
} from "../src/meter.ts";

interface Case {
  name: string;
  start: number;
  configs: string[][];
  steps: string[];
}

const { cases } = JSON.parse(readFileSync(new URL("../../spec/vectors.json", import.meta.url), "utf8")) as {
  cases: Case[];
};

for (const c of cases) {
  test(`vectors: ${c.name}`, () => {
    const configs: MeterConfig[] = c.configs.map(([floor, limitBps, window]) => ({
      floor: BigInt(floor!),
      limitBps: BigInt(limitBps!),
      window: BigInt(window!),
    }));
    let cfg = configs[0]!;
    let s: MeterState = { level: cfg.floor, anchor: 0n, tracked: 0n, updatedAt: BigInt(c.start) };
    for (let i = 0; i < c.steps.length; i += 8) {
      const [op, now, amount, calm, instant, level, anchor, tracked] = c.steps.slice(i, i + 8).map(BigInt) as [
        bigint, bigint, bigint, bigint, bigint, bigint, bigint, bigint,
      ];
      let out = 0n;
      if (op === 0n) s = advance(s, cfg, now);
      else if (op === 1n) s = inflow(s, cfg, now, amount);
      else if (op === 2n) ({ state: s, instant: out } = outflow(s, cfg, now, amount, calm === 1n));
      else if (op === 3n) s = restore(s, cfg, now, amount);
      else if (op === 4n) {
        const next = configs[Number(amount)]!;
        s = reconfigure(s, cfg, next, now);
        cfg = next;
      } else s = settle(s, cfg);
      assert.deepEqual([out, s.level, s.anchor, s.tracked], [instant, level, anchor, tracked], `step ${i / 8}`);
    }
  });
}

test("the vector file is complete", () => assert.ok(cases.length > 40));

test("secondsUntilInstant returns the first second that works", () => {
  const cfg: MeterConfig = { floor: 0n, limitBps: 1_000n, window: 86_400n };
  let seed = 7;
  const next = (n: number) => (seed = (seed * 48_271) % 2_147_483_647) % n;
  for (let i = 0; i < 300; i++) {
    const tracked = BigInt(next(1_000_000));
    const anchor = (tracked * BigInt(next(101))) / 100n;
    const s: MeterState = { level: BigInt(next(150_000)), anchor, tracked, updatedAt: 1_000n };
    const now = 1_000n + BigInt(next(90_000));
    const amount = BigInt(next(120_000));
    const wait = secondsUntilInstant(s, cfg, now, amount);
    const level = (t: bigint) => advance(s, cfg, t).level;
    if (wait === null) {
      assert.ok(capacity(cfg, tracked) < amount || now >= s.updatedAt + cfg.window);
      assert.ok(level(now + 10n * cfg.window) < amount);
    } else {
      assert.ok(level(now + wait) >= amount);
      if (wait > 0n) assert.ok(level(now + wait - 1n) < amount);
    }
  }
});

test("time cannot run backwards", () => {
  const s: MeterState = { level: 0n, anchor: 0n, tracked: 0n, updatedAt: 10n };
  assert.throws(() => advance(s, { floor: 0n, limitBps: 0n, window: 3_600n }, 9n), RangeError);
});
