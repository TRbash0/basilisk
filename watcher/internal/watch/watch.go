// Package watch follows a Basilisk instance. It replays the logs, recomputes every decision of the meter, and
// compares the outcome with the contract. It reads; it never signs or sends a transaction.
package watch

import (
	"context"
	"fmt"
	"math/big"
	"slices"
	"strings"
	"time"

	"github.com/TRbash0/basilisk/watcher/internal/meter"
	"github.com/TRbash0/basilisk/watcher/internal/rpc"
)

const span = 2_000 // blocks per eth_getLogs request

type Severity string

const (
	Info     Severity = "info"
	Warning  Severity = "warning"
	Critical Severity = "critical"
)

type Alert struct {
	Time     string   `json:"time"`
	Block    uint64   `json:"block"`
	Tx       string   `json:"tx,omitempty"`
	Severity Severity `json:"severity"`
	Rule     string   `json:"rule"`
	Asset    string   `json:"asset,omitempty"`
	Message  string   `json:"message"`
}

func newAlert(l rpc.Log, at uint64, severity Severity, rule, asset, message string) Alert {
	return Alert{
		Time:  time.Unix(int64(at), 0).UTC().Format(time.RFC3339),
		Block: l.Block, Tx: l.Tx, Severity: severity, Rule: rule, Asset: asset, Message: message,
	}
}

// Chain is what the watcher needs from a node. *rpc.Client implements it.
type Chain interface {
	Head(ctx context.Context) (uint64, error)
	Block(ctx context.Context, number uint64) (rpc.Block, error)
	Logs(ctx context.Context, address string, from, to uint64) ([]rpc.Log, error)
	Call(ctx context.Context, to, data string, block uint64) ([]byte, error)
}

type Watcher struct {
	chain         Chain
	address       string
	from          uint64
	confirmations uint64

	next     uint64
	last     rpc.Block // last block that was processed, to notice reorganisations
	replay   *replay
	reported map[Alert]bool
}

// New watches the instance at address. from must not be later than the block of its deployment.
func New(chain Chain, address string, from, confirmations uint64) *Watcher {
	w := &Watcher{chain: chain, address: address, from: from, confirmations: confirmations, reported: map[Alert]bool{}}
	w.reset()
	return w
}

func (w *Watcher) reset() {
	w.next, w.last, w.replay = w.from, rpc.Block{}, newReplay()
}

// Step processes all blocks that are confirmed by now and returns the new alerts. After an error, alerts from the
// part that succeeded are still returned, and the next call continues where this one stopped.
func (w *Watcher) Step(ctx context.Context) ([]Alert, error) {
	head, err := w.chain.Head(ctx)
	if err != nil {
		return nil, err
	}
	if head < w.confirmations {
		return nil, nil
	}
	target := head - w.confirmations

	var alerts []Alert
	if w.last.Hash != "" {
		current, err := w.chain.Block(ctx, w.last.Number)
		if err != nil {
			return nil, err
		}
		if current.Hash != w.last.Hash {
			alerts = append(alerts, newAlert(rpc.Log{Block: current.Number}, current.Time, Warning, "reorganisation", "",
				"a confirmed block was replaced; replaying from the start"))
			w.reset()
		}
	}
	for w.next <= target {
		part, err := w.process(ctx, min(w.next+span-1, target))
		alerts = append(alerts, part...)
		if err != nil {
			return w.unseen(alerts), err
		}
	}
	part, err := w.compare(ctx)
	return w.unseen(append(alerts, part...)), err
}

// process fetches everything first and applies it afterwards, so that a failing request changes nothing.
func (w *Watcher) process(ctx context.Context, to uint64) ([]Alert, error) {
	logs, err := w.chain.Logs(ctx, w.address, w.next, to)
	if err != nil {
		return nil, err
	}
	end, err := w.chain.Block(ctx, to)
	if err != nil {
		return nil, err
	}
	blocks := map[uint64]rpc.Block{to: end}
	for _, l := range logs {
		b, found := blocks[l.Block]
		if !found {
			if b, err = w.chain.Block(ctx, l.Block); err != nil {
				return nil, err
			}
			blocks[l.Block] = b
		}
		if b.Hash != l.BlockHash {
			return nil, fmt.Errorf("block %d changed while it was read", l.Block)
		}
	}
	next := w.replay.clone()
	var alerts []Alert
	for _, l := range logs {
		part, err := next.apply(l, blocks[l.Block].Time)
		if err != nil {
			return nil, fmt.Errorf("transaction %s: %w", l.Tx, err)
		}
		alerts = append(alerts, part...)
	}
	alerts = append(alerts, next.endTransaction()...)
	w.replay, w.last, w.next = next, end, to+1
	return alerts, nil
}

// compare checks the replayed meters against the contract. A difference means that the contract does not follow
// the published rules, or that this program does not understand it. Both need a person.
func (w *Watcher) compare(ctx context.Context) ([]Alert, error) {
	var alerts []Alert
	ids := make([]string, 0, len(w.replay.touched))
	for id := range w.replay.touched {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	for _, id := range ids {
		raw, err := w.chain.Call(ctx, w.address, selectorMeterOf+strings.Repeat("0", 24)+id[2:], w.last.Number)
		if err != nil {
			return alerts, err
		}
		if len(raw) != 128 {
			return alerts, fmt.Errorf("meterOf returned %d bytes; is this a Basilisk instance?", len(raw))
		}
		word := func(i int) *big.Int { return new(big.Int).SetBytes(raw[i*32 : (i+1)*32]) }
		actual := meter.State{Level: word(0), Anchor: word(1), Tracked: word(2), UpdatedAt: word(3).Uint64()}
		a := w.replay.assets[id]
		if !a.state.Equal(actual) {
			alerts = append(alerts, newAlert(rpc.Log{Block: w.last.Number}, w.last.Time, Critical, "state-mismatch", id,
				fmt.Sprintf("the contract has %v, the replay has %v", actual, a.state)))
			a.state = actual // report it once and go on from what is real
			w.replay.assets[id] = a
		}
		delete(w.replay.touched, id)
	}
	return alerts, nil
}

// unseen drops alerts that were already returned. A replay after a reorganisation produces most of them again.
func (w *Watcher) unseen(alerts []Alert) []Alert {
	return slices.DeleteFunc(alerts, func(a Alert) bool {
		if w.reported[a] {
			return true
		}
		w.reported[a] = true
		return false
	})
}
