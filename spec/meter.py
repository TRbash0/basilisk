"""Reference model of the Basilisk meter. It is written to be read next to SPEC.md, not to be fast."""

from dataclasses import dataclass

BPS = 10_000


@dataclass(frozen=True)
class Config:
    floor: int
    limit_bps: int
    window: int


@dataclass
class State:
    level: int
    anchor: int
    tracked: int
    updated_at: int


def capacity(cfg: Config, anchor: int) -> int:
    return max(cfg.floor, anchor * cfg.limit_bps // BPS)


def advance(s: State, cfg: Config, now: int) -> None:
    elapsed = min(now - s.updated_at, cfg.window)
    if elapsed == 0:
        return
    s.anchor += (s.tracked - s.anchor) * elapsed // cfg.window
    cap = capacity(cfg, s.anchor)
    s.level = min(cap, s.level + cap * elapsed // cfg.window)
    s.updated_at = now


def inflow(s: State, cfg: Config, now: int, amount: int) -> None:
    advance(s, cfg, now)
    s.tracked += amount
    s.level += amount  # may be above the capacity until the transaction ends


def settle(s: State, cfg: Config) -> None:
    """Ends a transaction."""
    s.level = min(s.level, capacity(cfg, s.anchor))


def outflow(s: State, cfg: Config, now: int, amount: int, calm: bool) -> int:
    advance(s, cfg, now)
    instant = min(amount, s.level) if calm else 0
    s.level -= instant
    s.tracked = max(0, s.tracked - amount)
    s.anchor = min(s.anchor, s.tracked)
    return instant


def restore(s: State, cfg: Config, now: int, amount: int) -> None:
    advance(s, cfg, now)
    s.tracked += amount


def reconfigure(s: State, old: Config, new: Config, now: int) -> None:
    advance(s, old, now)
    settle(s, new)
