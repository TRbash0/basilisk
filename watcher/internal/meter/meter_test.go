package meter

import (
	"encoding/json"
	"math/big"
	"os"
	"testing"
)

func number(t *testing.T, s string) *big.Int {
	t.Helper()
	n, ok := new(big.Int).SetString(s, 10)
	if !ok {
		t.Fatalf("not a number: %q", s)
	}
	return n
}

func TestVectors(t *testing.T) {
	raw, err := os.ReadFile("../../../spec/vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Cases []struct {
			Name    string
			Start   uint64
			Configs [][]string
			Steps   []string
		}
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.Cases) < 40 {
		t.Fatalf("the vector file is missing cases: %d", len(file.Cases))
	}
	for _, c := range file.Cases {
		t.Run(c.Name, func(t *testing.T) {
			var configs []Config
			for _, raw := range c.Configs {
				configs = append(configs, Config{
					Floor:    number(t, raw[0]),
					LimitBps: number(t, raw[1]).Uint64(),
					Window:   number(t, raw[2]).Uint64(),
				})
			}
			cfg := configs[0]
			s := New(cfg, c.Start)
			for i := 0; i < len(c.Steps); i += 8 {
				var row [8]*big.Int
				for k := range row {
					row[k] = number(t, c.Steps[i+k])
				}
				now, amount, instant := row[1].Uint64(), row[2], new(big.Int)
				var err error
				switch row[0].Uint64() {
				case 0:
					err = s.Advance(cfg, now)
				case 1:
					err = s.Credit(cfg, now, amount)
				case 2:
					instant, err = s.Spend(cfg, now, amount, row[3].Sign() != 0)
				case 3:
					err = s.Restore(cfg, now, amount)
				case 4:
					next := configs[amount.Uint64()]
					err = s.Reconfigure(cfg, next, now)
					cfg = next
				case 5:
					s.Settle(cfg)
				}
				if err != nil {
					t.Fatalf("step %d: %v", i/8, err)
				}
				want := State{Level: row[5], Anchor: row[6], Tracked: row[7], UpdatedAt: now}
				if instant.Cmp(row[4]) != 0 || !s.Equal(want) {
					t.Fatalf("step %d: got %v %+v, want %v %+v", i/8, instant, s, row[4], want)
				}
			}
		})
	}
}

func TestTimeCannotRunBackwards(t *testing.T) {
	cfg := Config{Floor: new(big.Int), Window: 3600}
	s := New(cfg, 100)
	if err := s.Advance(cfg, 99); err != ErrTimeReversed {
		t.Fatalf("got %v", err)
	}
}
