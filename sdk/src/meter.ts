/**
 * The meter from contracts/src/Meter.sol, off chain. It gives the same answers to the last unit;
 * test/meter.test.ts replays spec/vectors.json to keep it that way.
 */

const BPS = 10_000n;

export interface MeterConfig {
  /** Burst that is always available, in token units. */
  floor: bigint;
  /** Burst as a share of the anchor. */
  limitBps: bigint;
  /** Seconds an empty meter needs to refill. */
  window: bigint;
}

export interface MeterState {
  level: bigint;
  anchor: bigint;
  tracked: bigint;
  updatedAt: bigint;
}

const min = (a: bigint, b: bigint) => (a < b ? a : b);
const max = (a: bigint, b: bigint) => (a > b ? a : b);

export function capacity(cfg: MeterConfig, anchor: bigint): bigint {
  return max(cfg.floor, (anchor * cfg.limitBps) / BPS);
}

export function advance(s: MeterState, cfg: MeterConfig, now: bigint): MeterState {
  if (now < s.updatedAt) throw new RangeError("time runs backwards");
  const elapsed = min(now - s.updatedAt, cfg.window);
  if (elapsed === 0n) return s;
  const anchor = s.anchor + ((s.tracked - s.anchor) * elapsed) / cfg.window;
  const cap = capacity(cfg, anchor);
  return { level: min(cap, s.level + (cap * elapsed) / cfg.window), anchor, tracked: s.tracked, updatedAt: now };
}

/** The level may be above the capacity until the transaction ends; see `settle`. */
export function inflow(s: MeterState, cfg: MeterConfig, now: bigint, amount: bigint): MeterState {
  const a = advance(s, cfg, now);
  return { ...a, tracked: a.tracked + amount, level: a.level + amount };
}

/** Ends a transaction. What `meterOf` returns is always settled. */
export function settle(s: MeterState, cfg: MeterConfig): MeterState {
  return { ...s, level: min(s.level, capacity(cfg, s.anchor)) };
}

export function outflow(
  s: MeterState,
  cfg: MeterConfig,
  now: bigint,
  amount: bigint,
  calm = true,
): { state: MeterState; instant: bigint; delayed: bigint } {
  const a = advance(s, cfg, now);
  const instant = calm ? min(amount, a.level) : 0n;
  const tracked = max(0n, a.tracked - amount);
  return {
    state: { level: a.level - instant, tracked, anchor: min(a.anchor, tracked), updatedAt: a.updatedAt },
    instant,
    delayed: amount - instant,
  };
}

export function restore(s: MeterState, cfg: MeterConfig, now: bigint, amount: bigint): MeterState {
  const a = advance(s, cfg, now);
  return { ...a, tracked: a.tracked + amount };
}

export function reconfigure(s: MeterState, old: MeterConfig, next: MeterConfig, now: bigint): MeterState {
  return settle(advance(s, old, now), next);
}

/**
 * How long to wait until `amount` can leave in one piece, if nobody else uses the meter meanwhile.
 * Returns null when it is larger than a full bucket: then it never can, and the excess has to take the delay.
 */
export function secondsUntilInstant(
  s: MeterState,
  cfg: MeterConfig,
  now: bigint,
  amount: bigint,
): bigint | null {
  const levelAt = (time: bigint) => advance(s, cfg, time).level;
  if (levelAt(now) >= amount) return 0n;
  // From the next second on the level only rises, until one window after the last update.
  let low = now + 1n;
  let high = max(low, s.updatedAt + cfg.window);
  if (levelAt(high) < amount) return null;
  while (low < high) {
    const middle = (low + high) / 2n;
    if (levelAt(middle) >= amount) high = middle;
    else low = middle + 1n;
  }
  return low - now;
}
