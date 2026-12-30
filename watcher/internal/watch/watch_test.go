package watch

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"slices"
	"strings"
	"testing"

	"github.com/TRbash0/basilisk/watcher/internal/meter"
	"github.com/TRbash0/basilisk/watcher/internal/rpc"
)

const (
	instance = "0x00000000000000000000000000000000000000ba"
	token    = "0x00000000000000000000000000000000000000aa"
	vault    = "0x00000000000000000000000000000000000000bb"
	thief    = "0x00000000000000000000000000000000000000cc"
	saver    = "0x00000000000000000000000000000000000000dd"
	day      = 86_400
)

// fakeChain holds blocks and logs, and a contract state that the tests can set.
type fakeChain struct {
	blocks []rpc.Block
	logs   []rpc.Log
	state  meter.State   // the contract after the last block
	past   []meter.State // the contract after each earlier block
	cfg    meter.Config
	fail   string // name of a method that should fail
}

func (f *fakeChain) broken(method string) error {
	if f.fail == method {
		return errors.New("node is down")
	}
	return nil
}

func (f *fakeChain) Head(context.Context) (uint64, error) {
	return uint64(len(f.blocks) - 1), f.broken("Head")
}

func (f *fakeChain) Block(_ context.Context, n uint64) (rpc.Block, error) {
	return f.blocks[n], f.broken("Block")
}

func (f *fakeChain) Logs(_ context.Context, _ string, from, to uint64) ([]rpc.Log, error) {
	var out []rpc.Log
	for _, l := range f.logs {
		if l.Block >= from && l.Block <= to {
			out = append(out, l)
		}
	}
	return out, f.broken("Logs")
}

func (f *fakeChain) Call(_ context.Context, _, _ string, block uint64) ([]byte, error) {
	s := f.state
	if block < uint64(len(f.past)) {
		s = f.past[block]
	}
	s.Settle(f.cfg)
	return words(s.Level, s.Anchor, s.Tracked, new(big.Int).SetUint64(s.UpdatedAt)), f.broken("Call")
}

func words(values ...*big.Int) []byte {
	var out []byte
	for _, v := range values {
		out = append(out, v.FillBytes(make([]byte, 32))...)
	}
	return out
}

func num(n int64) *big.Int { return big.NewInt(n) }

func topic(value string) string { return "0x" + fmt.Sprintf("%064s", strings.TrimPrefix(value, "0x")) }

// mine appends a block whose logs belong to one transaction.
func (f *fakeChain) mine(wait uint64, logs ...rpc.Log) uint64 {
	n := uint64(len(f.blocks))
	b := rpc.Block{Number: n, Time: 1_800_000_000, Hash: fmt.Sprintf("0xb%d", n)}
	if n > 0 {
		b.Time = f.blocks[n-1].Time + wait
		f.past = append(f.past, f.state)
	}
	f.blocks = append(f.blocks, b)
	for _, l := range logs {
		l.Block, l.BlockHash, l.Tx = n, b.Hash, fmt.Sprintf("0xt%d", n)
		f.logs = append(f.logs, l)
	}
	return b.Time
}

func logOf(topics []string, data ...*big.Int) rpc.Log {
	return rpc.Log{Topics: topics, Data: words(data...)}
}

func inflow(amount int64) rpc.Log {
	return logOf([]string{topicInflow, topic(token), topic(vault)}, num(amount))
}

func outflow(instant, delayed, calm int64) rpc.Log { return outflowTo(thief, instant, delayed, calm) }

func outflowTo(who string, instant, delayed, calm int64) rpc.Log {
	return logOf([]string{topicOutflow, topic(token), topic(vault), topic(who)}, num(instant), num(delayed), num(calm))
}

func quarantined(id string, amount int64) rpc.Log {
	return logOf([]string{topicQuarantined, topic(id), topic(token), topic(thief)}, num(0), num(amount), num(1_800_000_000+2*day))
}

// deployed is a chain with one asset: 10% per day, 10,000 units inside, limit full.
func deployed(t *testing.T) *fakeChain {
	t.Helper()
	f := &fakeChain{cfg: meter.Config{Floor: num(0), LimitBps: 1_000, Window: day}}
	f.mine(0)
	at := f.mine(12, logOf([]string{topicConfigSet, topic(token)}, num(0), num(1_000), num(day), num(day)))
	f.state = meter.New(f.cfg, at)
	at = f.mine(12, inflow(10_000))
	must(t, f.state.Credit(f.cfg, at, num(10_000)))
	return f
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func step(t *testing.T, w *Watcher) []Alert {
	t.Helper()
	alerts, err := w.Step(context.Background())
	must(t, err)
	return alerts
}

func rules(alerts []Alert) (out []string) {
	for _, a := range alerts {
		out = append(out, string(a.Severity)+":"+a.Rule)
	}
	return out
}

func expect(t *testing.T, alerts []Alert, want ...string) {
	t.Helper()
	if got := rules(alerts); !slices.Equal(got, want) {
		t.Fatalf("got %v, want %v\n%+v", got, want, alerts)
	}
}

func TestTheftIsReportedWithTheClaimToHold(t *testing.T) {
	f := deployed(t)
	w := New(f, instance, 0, 0)
	expect(t, step(t, w), "info:config-set")

	at := f.mine(day, outflow(1_000, 9_000, 1), quarantined("5", 9_000))
	_, err := f.state.Spend(f.cfg, at, num(10_000), true)
	must(t, err)
	alerts := step(t, w)
	expect(t, alerts, "critical:delayed-exit")
	if !strings.Contains(alerts[0].Message, "hold(5)") || !strings.Contains(alerts[0].Message, "90.0%") {
		t.Fatalf("got %q", alerts[0].Message)
	}
	expect(t, step(t, w)) // nothing new, nothing repeated

	at = f.mine(60, logOf([]string{topicHeld, topic("5")}, num(int64(at)+4*day)))
	at = f.mine(60, logOf([]string{topicClawedBack, topic("5"), topic(vault)}, num(9_000)))
	must(t, f.state.Restore(f.cfg, at, num(9_000)))
	expect(t, step(t, w), "warning:held", "warning:clawed-back")
}

func TestSuspiciousExitIsCriticalEvenWhenSmall(t *testing.T) {
	f := deployed(t)
	at := f.mine(day, outflow(0, 1, 0), quarantined("1", 1))
	_, err := f.state.Spend(f.cfg, at, num(1), false)
	must(t, err)
	expect(t, step(t, New(f, instance, 0, 0)), "info:config-set", "critical:delayed-exit")
}

func TestDelayedPartThatNeverArrives(t *testing.T) {
	f := deployed(t)
	at := f.mine(day, outflow(1_000, 500, 1))
	_, err := f.state.Spend(f.cfg, at, num(1_500), true)
	must(t, err)
	alerts := step(t, New(f, instance, 0, 0))
	expect(t, alerts, "info:config-set", "warning:limit-nearly-used", "critical:missing-quarantine")
}

func TestNearlyUsedLimitNamesTheLargestTaker(t *testing.T) {
	f := deployed(t)
	exit := func(wait uint64, who string, amount int64) {
		at := f.mine(wait, outflowTo(who, amount, 0, 1))
		_, err := f.state.Spend(f.cfg, at, num(amount), true)
		must(t, err)
	}
	exit(day, saver, 600) // the largest of all, but out of the window when the limit runs low
	exit(day, saver, 200)
	exit(60, thief, 300)
	w := New(f, instance, 0, 0)
	expect(t, step(t, w), "info:config-set")

	exit(60, thief, 300)
	alerts := step(t, w)
	expect(t, alerts, "warning:limit-nearly-used")
	if !strings.Contains(alerts[0].Message, thief+" got 75% of what left at once in the last 24h0m0s") {
		t.Fatalf("got %q", alerts[0].Message)
	}
}

// A thief may wait for somebody else's deposit and come right behind it, in the same block. The deposit counts for
// its own transaction only.
func TestADepositDoesNotCountForTheNextTransaction(t *testing.T) {
	for _, c := range []struct {
		instant int64
		want    []string
	}{
		{1_000, []string{"info:config-set", "warning:limit-nearly-used"}},
		{5_000, []string{"info:config-set", "critical:meter-mismatch", "warning:limit-nearly-used"}},
	} {
		f := deployed(t)
		at := f.mine(day, inflow(4_000), outflow(c.instant, 0, 1))
		f.logs[len(f.logs)-1].Tx = "0xbehind"
		must(t, f.state.Credit(f.cfg, at, num(4_000)))
		f.state.Settle(f.cfg)
		_, err := f.state.Spend(f.cfg, at, num(c.instant), true)
		must(t, err)
		expect(t, step(t, New(f, instance, 0, 0)), c.want...)
	}
}

func TestContractThatBreaksItsOwnRules(t *testing.T) {
	f := deployed(t)
	at := f.mine(day, outflow(4_000, 0, 1)) // four times the limit
	f.state = meter.State{Level: num(0), Anchor: num(6_000), Tracked: num(6_000), UpdatedAt: at}
	w := New(f, instance, 0, 0)
	alerts := step(t, w)
	expect(t, alerts, "info:config-set", "critical:meter-mismatch", "warning:limit-nearly-used")

	f.mine(60, inflow(1))
	f.state.UpdatedAt += 60 // but the balance does not move
	expect(t, step(t, w), "critical:state-mismatch")
	f.mine(60)
	expect(t, step(t, w)) // reported once
}

func TestAnnouncedLoosening(t *testing.T) {
	f := deployed(t)
	var selector string
	for s, name := range announced {
		if name == "setConfig" {
			selector = s
		}
	}
	call, _ := hex.DecodeString(selector[2:] + strings.Repeat("0", 56))
	l := logOf([]string{topicChangeQueued, topic("77")}, num(1_800_500_000), num(64), num(int64(len(call))))
	l.Data = append(l.Data, call...)
	f.mine(12, l)
	alerts := step(t, New(f, instance, 0, 0))
	expect(t, alerts, "info:config-set", "critical:loosening-announced")
	if !strings.HasPrefix(alerts[1].Message, "setConfig can be applied from 2027-01-") {
		t.Fatalf("got %q", alerts[1].Message)
	}
}

func TestConfirmations(t *testing.T) {
	f := deployed(t)
	w := New(f, instance, 0, 2)
	expect(t, step(t, w)) // block 1 is not deep enough yet
	f.mine(12)
	expect(t, step(t, w), "info:config-set")
}

func TestReorganisationIsReplayedWithoutRepeatingAlerts(t *testing.T) {
	f := deployed(t)
	w := New(f, instance, 0, 0)
	step(t, w)

	f.blocks[2].Hash = "0xother"
	f.logs[1].BlockHash = "0xother"
	f.logs[1] = func() rpc.Log { l := inflow(4_000); l.Block, l.BlockHash, l.Tx = 2, "0xother", "0xnew"; return l }()
	f.state = meter.New(f.cfg, f.blocks[1].Time)
	must(t, f.state.Credit(f.cfg, f.blocks[2].Time, num(4_000)))
	expect(t, step(t, w), "warning:reorganisation")
	if w.replay.assets[token].state.Tracked.Int64() != 4_000 {
		t.Fatal("the old branch was not dropped")
	}
}

func TestFailuresChangeNothing(t *testing.T) {
	for _, method := range []string{"Head", "Block", "Logs", "Call"} {
		f := deployed(t)
		w := New(f, instance, 0, 0)
		f.fail = method
		before, err := w.Step(context.Background())
		if err == nil {
			t.Fatalf("%s: the error was swallowed", method)
		}
		f.fail = ""
		if got := append(rules(before), rules(step(t, w))...); !slices.Equal(got, []string{"info:config-set"}) {
			t.Fatalf("%s: got %v", method, got)
		}
	}
}

func TestStartingTooLateIsExplained(t *testing.T) {
	f := deployed(t)
	_, err := New(f, instance, 2, 0).Step(context.Background())
	if err == nil || !strings.Contains(err.Error(), "deployment block") {
		t.Fatalf("got %v", err)
	}
}

func TestShortLogsAreAnErrorNotAPanic(t *testing.T) {
	for _, topic0 := range []string{
		topicConfigSet, topicSeeded, topicInflow, topicOutflow, topicQuarantined, topicClawedBack, topicHeld, topicUnheld,
		topicReleased, topicRedirected, topicFrozen, topicChangeQueued, topicChangeApplied, topicChangeCancelled,
		topicOwnershipTransferStarted,
	} {
		f := &fakeChain{}
		f.mine(0, rpc.Log{Topics: []string{topic0}})
		if _, err := New(f, instance, 0, 0).Step(context.Background()); err == nil {
			t.Errorf("no error for %s", topic0)
		}
	}
}
