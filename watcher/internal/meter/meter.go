// Package meter is the off-chain copy of contracts/src/Meter.sol. The watcher uses it to recompute what the
// contract should have done. The test replays spec/vectors.json.
package meter

import (
	"errors"
	"math/big"
)

var bps = big.NewInt(10_000)

// ErrTimeReversed means that an event is older than the state it is applied to.
var ErrTimeReversed = errors.New("meter: time runs backwards")

type Config struct {
	Floor    *big.Int // burst that is always available, in token units
	LimitBps uint64   // burst as a share of the anchor
	Window   uint64   // seconds an empty meter needs to refill
}

// State is a value: the methods replace the numbers and never change them in place, so copies are safe.
type State struct {
	Level, Anchor, Tracked *big.Int
	UpdatedAt              uint64
}

// New is the state of an asset right after its first configuration.
func New(cfg Config, now uint64) State {
	return State{Level: cfg.Floor, Anchor: new(big.Int), Tracked: new(big.Int), UpdatedAt: now}
}

// Seeded is the state after the setup call that records an existing balance.
func Seeded(cfg Config, balance *big.Int, now uint64) State {
	return State{Level: cfg.Capacity(balance), Anchor: balance, Tracked: balance, UpdatedAt: now}
}

// Capacity is the size of a full bucket.
func (c Config) Capacity(anchor *big.Int) *big.Int {
	return maximum(c.Floor, mulDiv(anchor, new(big.Int).SetUint64(c.LimitBps), bps))
}

func (s *State) Advance(cfg Config, now uint64) error {
	if now < s.UpdatedAt {
		return ErrTimeReversed
	}
	elapsed := new(big.Int).SetUint64(min(now-s.UpdatedAt, cfg.Window))
	if elapsed.Sign() == 0 {
		return nil
	}
	window := new(big.Int).SetUint64(cfg.Window)
	gap := new(big.Int).Sub(s.Tracked, s.Anchor)
	s.Anchor = new(big.Int).Add(s.Anchor, mulDiv(gap, elapsed, window))
	capacity := cfg.Capacity(s.Anchor)
	s.Level = minimum(capacity, new(big.Int).Add(s.Level, mulDiv(capacity, elapsed, window)))
	s.UpdatedAt = now
	return nil
}

// Credit records an inflow. The level may be above the capacity until the transaction ends; see Settle.
func (s *State) Credit(cfg Config, now uint64, amount *big.Int) error {
	if err := s.Advance(cfg, now); err != nil {
		return err
	}
	s.Tracked = new(big.Int).Add(s.Tracked, amount)
	s.Level = new(big.Int).Add(s.Level, amount)
	return nil
}

// Settle ends a transaction: it cuts the level back to a full bucket.
func (s *State) Settle(cfg Config) {
	s.Level = minimum(s.Level, cfg.Capacity(s.Anchor))
}

// Spend returns the part of the outflow that may leave now.
func (s *State) Spend(cfg Config, now uint64, amount *big.Int, calm bool) (*big.Int, error) {
	if err := s.Advance(cfg, now); err != nil {
		return nil, err
	}
	instant := new(big.Int)
	if calm {
		instant = minimum(amount, s.Level)
	}
	s.Level = new(big.Int).Sub(s.Level, instant)
	s.Tracked = maximum(new(big.Int), new(big.Int).Sub(s.Tracked, amount))
	s.Anchor = minimum(s.Anchor, s.Tracked)
	return instant, nil
}

func (s *State) Restore(cfg Config, now uint64, amount *big.Int) error {
	if err := s.Advance(cfg, now); err != nil {
		return err
	}
	s.Tracked = new(big.Int).Add(s.Tracked, amount)
	return nil
}

func (s *State) Reconfigure(old, next Config, now uint64) error {
	if err := s.Advance(old, now); err != nil {
		return err
	}
	s.Settle(next)
	return nil
}

func (s State) Equal(o State) bool {
	return s.Level.Cmp(o.Level) == 0 && s.Anchor.Cmp(o.Anchor) == 0 && s.Tracked.Cmp(o.Tracked) == 0 &&
		s.UpdatedAt == o.UpdatedAt
}

func mulDiv(a, b, c *big.Int) *big.Int {
	product := new(big.Int).Mul(a, b)
	return product.Quo(product, c)
}

func minimum(a, b *big.Int) *big.Int {
	if a.Cmp(b) < 0 {
		return a
	}
	return b
}

func maximum(a, b *big.Int) *big.Int {
	if a.Cmp(b) > 0 {
		return a
	}
	return b
}
