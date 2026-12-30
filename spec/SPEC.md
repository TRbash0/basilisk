# The meter

The meter decides how much of one asset may leave a protocol right now. This document defines it completely.
[`meter.py`](meter.py) is the same thing as code, and [`vectors.json`](vectors.json) holds histories with the
expected state after every step. An implementation is correct if it reproduces them exactly.

All numbers are integers. Division rounds down. Amounts are in the smallest unit of the token, time is in seconds.

## Parameters

| Name | Meaning | Allowed by the contract |
|---|---|---|
| `floor` | burst that is always available | any amount |
| `limitBps` | burst as a share of the anchor, in 1/10,000 | 0 to 10,000 |
| `window` | time an empty meter needs to refill | 1 hour to 30 days |

## State

| Name | Meaning |
|---|---|
| `level` | amount that can leave now |
| `anchor` | slow copy of `tracked` that sizes the burst, never above it |
| `tracked` | inflows minus outflows, as reported by the protocol |
| `updatedAt` | time of the last change |

A new meter has `level = floor`, `anchor = 0` and `tracked = 0`.

    capacity(anchor) = max(floor, anchor * limitBps / 10000)

## Operations

Every operation except `settle` starts with `advance`.

**advance(now).** Let `t = min(now - updatedAt, window)`. If `t = 0`, nothing changes. Otherwise, in this order:

    anchor    = anchor + (tracked - anchor) * t / window
    level     = min(capacity(anchor), level + capacity(anchor) * t / window)
    updatedAt = now

**inflow(x).** `tracked += x` and `level += x`. The level may now be above the capacity, until the transaction ends.

**settle.** Ends a transaction: `level = min(level, capacity(anchor))`. A contract is not told when that happens. The
Solidity version therefore settles in every call and keeps the difference in transient storage, which ends with the
transaction.

**outflow(x, calm).** `instant = min(x, level)` if calm, otherwise 0. Then `level -= instant`,
`tracked = max(0, tracked - x)` and `anchor = min(anchor, tracked)`. The result is `instant`; the caller has to
delay `x - instant`.

**restore(x).** A delayed amount came back: `tracked += x`. The level does not change, because the amount never
used it.

**reconfigure(new).** `advance` with the old parameters, then `settle` with the new ones.

## What follows from this

**Bounded loss.** Let `C` be the largest capacity in a period of `T` seconds. The amount that leaves instantly in
that period is at most

    level at the start + inflows + C * T / window

because an outflow can only use the level, and only inflows and `advance` raise it. One transaction can take at
most one full bucket more than it brought in, because `settle` leaves nothing above a full bucket to the next one. A
period of one window can take at most two, plus what comes in.

**Splitting is useless.** Within one second, many small exits get exactly as much out as one large exit.

**Touching the meter is useless.** An extra `advance` in between never makes the anchor or the level larger. The
anchor closes the fraction `t / window` of its gap. Two steps close `a + b - ab` of it, one step closes `a + b`.

The contract tests check all three on random inputs.

## Vector format

`steps` is a flat list of rows with the columns named in the file: operation, time, amount, calm, and the expected
instant, level, anchor and tracked. The operations are 0 advance, 1 inflow, 2 outflow, 3 restore, 4 reconfigure,
5 settle. For 4, the amount is an index into `configs`. Numbers are strings because many are larger than 2^53.

Run `python spec/generate.py` after a change to the rules, and `python spec/generate.py --check` to see whether the
file is current.
