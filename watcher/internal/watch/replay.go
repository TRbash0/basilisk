package watch

import (
	"encoding/hex"
	"errors"
	"fmt"
	"maps"
	"math/big"
	"slices"
	"time"

	"github.com/TRbash0/basilisk/watcher/internal/meter"
	"github.com/TRbash0/basilisk/watcher/internal/rpc"
)

type asset struct {
	cfg     meter.Config
	state   meter.State
	payouts []payout // within the last window, oldest first
}

// payout is the part of one exit that left at once.
type payout struct {
	at     uint64
	to     string
	amount *big.Int
}

type claim struct {
	asset  string
	amount *big.Int
}

// exit is the delayed part of an outflow that has not shown up in quarantine yet.
type exit struct {
	asset, to string
	delayed   *big.Int
	share     float64
	calm      bool
}

// replay is everything that follows from the logs alone. It is copied before a batch of logs is applied, so a
// failure in the middle of a batch leaves nothing half done.
type replay struct {
	assets  map[string]asset
	claims  map[string]claim
	touched map[string]bool // assets that changed since the last comparison with the contract
	tx      string          // transaction of the last log
	open    []exit
	openIn  rpc.Log
	openAt  uint64
}

func newReplay() *replay {
	return &replay{assets: map[string]asset{}, claims: map[string]claim{}, touched: map[string]bool{}}
}

func (r *replay) clone() *replay {
	c := *r
	c.assets, c.claims, c.touched = maps.Clone(r.assets), maps.Clone(r.claims), maps.Clone(r.touched)
	c.open = slices.Clone(r.open)
	return &c
}

func (r *replay) apply(l rpc.Log, now uint64) ([]Alert, error) {
	var alerts []Alert
	if l.Tx != r.tx {
		alerts = r.endTransaction()
		r.tx = l.Tx
	}
	if len(l.Topics) == 0 {
		return alerts, nil
	}
	e := event{log: l}
	raise := func(severity Severity, rule, asset, format string, args ...any) {
		alerts = append(alerts, newAlert(l, now, severity, rule, asset, fmt.Sprintf(format, args...)))
	}

	switch l.Topics[0] {
	case topicConfigSet:
		id := e.address(1)
		cfg := meter.Config{Floor: e.word(0), LimitBps: e.word(1).Uint64(), Window: e.word(2).Uint64()}
		a, known := r.assets[id]
		if known {
			if err := a.state.Reconfigure(a.cfg, cfg, now); err != nil {
				return nil, err
			}
		} else {
			a.state = meter.New(cfg, now)
		}
		a.cfg = cfg
		r.set(id, a)
		raise(Info, "config-set", id, "limit %.2f%% per %s, floor %s, delay %s", float64(cfg.LimitBps)/100,
			duration(e.word(2)), cfg.Floor, duration(e.word(3)))

	case topicSeeded:
		id := e.address(1)
		a, err := r.known(id)
		if err != nil {
			return nil, err
		}
		a.state = meter.Seeded(a.cfg, e.word(0), now)
		r.set(id, a)

	case topicInflow:
		id := e.address(1)
		a, err := r.known(id)
		if err != nil {
			return nil, err
		}
		if err := a.state.Credit(a.cfg, now, e.word(0)); err != nil {
			return nil, err
		}
		r.set(id, a)

	case topicOutflow:
		id, to := e.address(1), e.address(3)
		instant, delayed, calm := e.word(0), e.word(1), e.word(2).Sign() != 0
		a, err := r.known(id)
		if err != nil {
			return nil, err
		}
		if err := a.state.Advance(a.cfg, now); err != nil {
			return nil, err
		}
		tracked, wasLow := a.state.Tracked, isLow(a)
		expected, err := a.state.Spend(a.cfg, now, new(big.Int).Add(instant, delayed), calm)
		if err != nil {
			return nil, err
		}
		if instant.Sign() > 0 {
			a.payouts = append(recent(a.payouts, a.cfg.Window, now), payout{now, to, instant})
		}
		r.set(id, a)
		if expected.Cmp(instant) != 0 {
			raise(Critical, "meter-mismatch", id, "the contract let %s leave at once, the rules allow %s", instant, expected)
		}
		if delayed.Sign() > 0 {
			r.open = append(r.open, exit{asset: id, to: to, delayed: delayed, share: share(delayed, tracked), calm: calm})
			r.openIn, r.openAt = l, now
		}
		if instant.Sign() > 0 && !wasLow && isLow(a) {
			who, part := largest(a.payouts)
			raise(Warning, "limit-nearly-used", id, "less than a quarter of the limit is left; larger exits will be delayed. "+
				"%s got %.0f%% of what left at once in the last %s", who, part*100, time.Duration(a.cfg.Window)*time.Second)
		}

	case topicQuarantined:
		number, id, to := e.uint(1), e.address(2), e.address(3)
		amount, releaseAt := e.word(1), e.word(2)
		r.claims[number] = claim{asset: id, amount: amount}
		i := slices.IndexFunc(r.open, func(x exit) bool { return x.asset == id && x.to == to })
		if i < 0 {
			raise(Warning, "unexpected-claim", id, "claim %s for %s has no outflow in the same transaction", number, to)
			break
		}
		x := r.open[i]
		r.open = slices.Delete(r.open, i, i+1)
		severity, why := Warning, "above the limit"
		if x.share >= 0.1 {
			severity = Critical
		}
		if !x.calm {
			severity, why = Critical, "frozen, or a gaze saw something wrong"
		}
		raise(severity, "delayed-exit", id, "claim %s: %s (%.1f%% of the balance) waits for %s until %s; %s. Guardian: hold(%s)",
			number, amount, x.share*100, to, clock(releaseAt), why, number)

	case topicClawedBack:
		number := e.uint(1)
		c, found := r.claims[number]
		if !found {
			return nil, fmt.Errorf("claim %s was opened before the watched range; start from the deployment block", number)
		}
		a, err := r.known(c.asset)
		if err != nil {
			return nil, err
		}
		if err := a.state.Restore(a.cfg, now, c.amount); err != nil {
			return nil, err
		}
		r.set(c.asset, a)
		raise(Warning, "clawed-back", c.asset, "claim %s: %s returned to %s", number, c.amount, e.address(2))

	case topicHeld:
		raise(Warning, "held", r.claims[e.uint(1)].asset, "claim %s waits until %s", e.uint(1), clock(e.word(0)))
	case topicUnheld:
		raise(Info, "unheld", r.claims[e.uint(1)].asset, "claim %s is due at %s again", e.uint(1), clock(e.word(0)))
	case topicReleased:
		raise(Info, "released", r.claims[e.uint(1)].asset, "claim %s: %s paid to %s", e.uint(1), e.word(0), e.address(2))
	case topicRedirected:
		raise(Warning, "redirected", r.claims[e.uint(1)].asset, "claim %s now goes to %s", e.uint(1), e.address(3))
	case topicFrozen:
		raise(Warning, "frozen", "", "every exit is delayed until %s", clock(e.word(0)))
	case topicUnfrozen:
		raise(Info, "unfrozen", "", "exits within the limit are instant again")
	case topicChangeQueued:
		raise(Critical, "loosening-announced", "", "%s can be applied from %s; cancelChange(%s) stops it",
			e.announcedCall(), clock(e.word(0)), e.topic(1))
	case topicChangeApplied:
		raise(Warning, "loosening-applied", "", "announcement %s took effect", e.topic(1))
	case topicChangeCancelled:
		raise(Info, "loosening-cancelled", "", "announcement %s was cancelled", e.topic(1))
	case topicOwnershipTransferStarted:
		raise(Warning, "owner-change", "", "ownership was offered to %s", e.address(2))
	}
	return alerts, e.err
}

// endTransaction settles the meters, because the next transaction finds at most a full bucket. Then it reports
// exits whose delayed part never reached the quarantine. The protected contract kept the money, or sent it
// somewhere else: its integration is broken or somebody found a way around it.
func (r *replay) endTransaction() []Alert {
	for id := range r.touched {
		a := r.assets[id]
		a.state.Settle(a.cfg)
		r.assets[id] = a
	}
	var alerts []Alert
	for _, x := range r.open {
		alerts = append(alerts, newAlert(r.openIn, r.openAt, Critical, "missing-quarantine", x.asset,
			fmt.Sprintf("%s for %s had to wait, but was never handed to Basilisk", x.delayed, x.to)))
	}
	r.open = nil
	return alerts
}

func (r *replay) set(id string, a asset) {
	r.assets[id] = a
	r.touched[id] = true
}

func (r *replay) known(id string) (asset, error) {
	a, found := r.assets[id]
	if !found {
		return a, fmt.Errorf("asset %s was configured before the watched range; start from the deployment block", id)
	}
	return a, nil
}

func isLow(a asset) bool {
	quarter := new(big.Int).Rsh(a.cfg.Capacity(a.state.Anchor), 2)
	return a.state.Level.Cmp(quarter) < 0
}

// recent drops the payouts that are older than the window.
func recent(payouts []payout, window, now uint64) []payout {
	for len(payouts) > 0 && payouts[0].at+window <= now {
		payouts = payouts[1:]
	}
	return payouts
}

// largest names the recipient with the largest part of the payouts. It tells one large account from a run of many.
func largest(payouts []payout) (who string, part float64) {
	total, most, sums := new(big.Int), new(big.Int), map[string]*big.Int{}
	for _, p := range payouts {
		if sums[p.to] == nil {
			sums[p.to] = new(big.Int)
		}
		sums[p.to].Add(sums[p.to], p.amount)
		total.Add(total, p.amount)
	}
	for _, p := range payouts { // not over the map: its order is random
		if sums[p.to].Cmp(most) > 0 {
			who, most = p.to, sums[p.to]
		}
	}
	return who, share(most, total)
}

func share(part, whole *big.Int) float64 {
	if whole.Sign() == 0 {
		return 1
	}
	f, _ := new(big.Rat).SetFrac(part, whole).Float64()
	return f
}

func duration(seconds *big.Int) time.Duration { return time.Duration(seconds.Int64()) * time.Second }

func clock(at *big.Int) string { return time.Unix(at.Int64(), 0).UTC().Format("2006-01-02 15:04 UTC") }

// event reads the arguments of a log. The first failure is kept in err and the zero value is returned.
type event struct {
	log rpc.Log
	err error
}

func (e *event) word(i int) *big.Int {
	if len(e.log.Data) < (i+1)*32 {
		e.err = errors.New("a log has less data than its event needs")
		return new(big.Int)
	}
	return new(big.Int).SetBytes(e.log.Data[i*32 : (i+1)*32])
}

func (e *event) topic(i int) string {
	if len(e.log.Topics) <= i || len(e.log.Topics[i]) != 66 {
		e.err = errors.New("a log has fewer topics than its event needs")
		return "0x" + fmt.Sprintf("%064d", 0)
	}
	return e.log.Topics[i]
}

func (e *event) address(i int) string { return "0x" + e.topic(i)[26:] }

func (e *event) uint(i int) string {
	n, ok := new(big.Int).SetString(e.topic(i)[2:], 16)
	if !ok {
		e.err = errors.New("a topic is not hexadecimal")
		return "0"
	}
	return n.String()
}

// announcedCall names the function in ChangeQueued(bytes32 indexed id, uint256 readyAt, bytes data).
func (e *event) announcedCall() string {
	const start = 96 // readyAt, offset, length
	if len(e.log.Data) < start+4 {
		return "an unknown change"
	}
	selector := "0x" + hex.EncodeToString(e.log.Data[start:start+4])
	if name, found := announced[selector]; found {
		return name
	}
	return "the call " + selector
}
