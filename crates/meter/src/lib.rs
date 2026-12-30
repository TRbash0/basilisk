//! The meter from `contracts/src/Meter.sol` for programs that are not on the EVM.
//!
//! It decides how much of an asset may leave a protocol right now. The limit is a bucket that refills with
//! time. Its size follows the protocol's balance through a slow copy, the anchor, so a large deposit cannot buy
//! a larger instant exit in the same moment. `spec/SPEC.md` has the rules; `tests/conformance.rs` replays the
//! shared vectors.
//!
//! No allocation, no floating point, no unsafe code. Amounts are `u128`, which also covers SPL tokens.
#![no_std]
#![forbid(unsafe_code)]

pub const BPS: u32 = 10_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Config {
    /// Burst that is always available, in token units.
    floor: u128,
    /// Burst as a share of the anchor.
    limit_bps: u32,
    /// Seconds an empty meter needs to refill.
    window: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// `limit_bps` is above 10_000 or `window` is zero.
    BadConfig,
    /// An amount does not fit into `u128`.
    Overflow,
    /// The clock went backwards.
    TimeReversed,
}

impl Config {
    pub const fn new(floor: u128, limit_bps: u32, window: u32) -> Result<Self, Error> {
        if limit_bps > BPS || window == 0 {
            return Err(Error::BadConfig);
        }
        Ok(Self {
            floor,
            limit_bps,
            window,
        })
    }

    pub const fn floor(&self) -> u128 {
        self.floor
    }

    /// Size of a full bucket.
    pub fn capacity(&self, anchor: u128) -> u128 {
        fraction(anchor, self.limit_bps, BPS).max(self.floor)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Meter {
    pub level: u128,
    pub anchor: u128,
    pub tracked: u128,
    pub updated_at: u64,
}

impl Meter {
    pub const fn new(cfg: &Config, now: u64) -> Self {
        Self {
            level: cfg.floor,
            anchor: 0,
            tracked: 0,
            updated_at: now,
        }
    }

    /// Moves the state forward to `now`.
    pub fn advance(&mut self, cfg: &Config, now: u64) -> Result<(), Error> {
        let elapsed = now.checked_sub(self.updated_at).ok_or(Error::TimeReversed)?;
        if elapsed == 0 {
            return Ok(());
        }
        let elapsed = elapsed.min(u64::from(cfg.window)) as u32;
        // The anchor never exceeds `tracked`; see `spend`.
        self.anchor += fraction(self.tracked - self.anchor, elapsed, cfg.window);
        let cap = cfg.capacity(self.anchor);
        self.level = self
            .level
            .saturating_add(fraction(cap, elapsed, cfg.window))
            .min(cap);
        self.updated_at = now;
        Ok(())
    }

    /// Records an inflow. The level may exceed the capacity until [`settle`](Self::settle), so that a deposit and
    /// a withdrawal in one transaction cancel out.
    pub fn credit(&mut self, cfg: &Config, now: u64, amount: u128) -> Result<(), Error> {
        let mut next = *self;
        next.advance(cfg, now)?;
        next.tracked = next.tracked.checked_add(amount).ok_or(Error::Overflow)?;
        next.level = next.level.checked_add(amount).ok_or(Error::Overflow)?;
        *self = next;
        Ok(())
    }

    /// Ends a transaction: cuts the level back to a full bucket. Otherwise a thief who comes right behind a large
    /// deposit could leave with all of it.
    ///
    /// A program that cannot tell where its transaction ends has to call this right after every `credit`. A
    /// deposit and a withdrawal in one transaction then no longer cancel out.
    pub fn settle(&mut self, cfg: &Config) {
        self.level = self.level.min(cfg.capacity(self.anchor));
    }

    /// Records an outflow and returns the part that may leave now. The rest has to wait.
    pub fn spend(&mut self, cfg: &Config, now: u64, amount: u128, calm: bool) -> Result<u128, Error> {
        self.advance(cfg, now)?;
        let instant = if calm { amount.min(self.level) } else { 0 };
        self.level -= instant;
        self.tracked = self.tracked.saturating_sub(amount);
        self.anchor = self.anchor.min(self.tracked);
        Ok(instant)
    }

    /// Records a delayed amount that came back. It never used the level, so it does not refill it.
    pub fn restore(&mut self, cfg: &Config, now: u64, amount: u128) -> Result<(), Error> {
        let mut next = *self;
        next.advance(cfg, now)?;
        next.tracked = next.tracked.checked_add(amount).ok_or(Error::Overflow)?;
        *self = next;
        Ok(())
    }

    /// Switches from `old` to `new`. A stricter limit applies in the same second.
    pub fn reconfigure(&mut self, old: &Config, new: &Config, now: u64) -> Result<(), Error> {
        self.advance(old, now)?;
        self.settle(new);
        Ok(())
    }
}

/// `floor(x * num / den)` for `num <= den`, without a 256-bit product.
///
/// With `x = q * den + r`, the result is `q * num + floor(r * num / den)`. The first term is at most `x`, and
/// `r * num` is below 2^64, so nothing here can overflow.
fn fraction(x: u128, num: u32, den: u32) -> u128 {
    debug_assert!(num <= den);
    let (num, den) = (u128::from(num), u128::from(den));
    x / den * num + x % den * num / den
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fraction_is_exact_at_the_edges() {
        assert_eq!(fraction(u128::MAX, 7, 7), u128::MAX);
        assert_eq!(fraction(u128::MAX, 0, 1), 0);
        assert_eq!(
            fraction(u128::MAX, u32::MAX - 1, u32::MAX),
            u128::MAX - u128::MAX / u128::from(u32::MAX)
        );
        for x in 0..200u128 {
            for den in 1..20 {
                for num in 0..=den {
                    assert_eq!(fraction(x, num, den), x * u128::from(num) / u128::from(den));
                }
            }
        }
    }

    #[test]
    fn a_failed_call_changes_nothing() {
        let cfg = Config::new(5, 1_000, 3_600).unwrap();
        let mut m = Meter::new(&cfg, 100);
        m.credit(&cfg, 100, u128::MAX - 5).unwrap();
        let before = m;
        assert_eq!(m.credit(&cfg, 200, u128::MAX), Err(Error::Overflow));
        assert_eq!(m.restore(&cfg, 200, u128::MAX), Err(Error::Overflow));
        assert_eq!(m.spend(&cfg, 99, 1, true), Err(Error::TimeReversed));
        assert_eq!(m, before);
    }

    #[test]
    fn bad_configs_are_refused() {
        assert_eq!(Config::new(0, 10_001, 1), Err(Error::BadConfig));
        assert_eq!(Config::new(0, 1, 0), Err(Error::BadConfig));
    }
}
