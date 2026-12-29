// Command basilisk-watch prints an alert, one JSON object per line, whenever a Basilisk instance delays an exit,
// is about to be loosened, or does something its rules do not allow.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"regexp"
	"time"

	"github.com/TRbash0/basilisk/watcher/internal/rpc"
	"github.com/TRbash0/basilisk/watcher/internal/watch"
)

const (
	exitError    = 2
	exitCritical = 3
)

func main() {
	rpcURL := flag.String("rpc", os.Getenv("RPC_URL"), "JSON-RPC endpoint; defaults to $RPC_URL")
	address := flag.String("address", "", "address of the Basilisk instance")
	from := flag.Uint64("from", 0, "block of its deployment, or earlier")
	confirmations := flag.Uint64("confirmations", 2, "blocks to stay behind the head")
	interval := flag.Duration("interval", 12*time.Second, "time between two polls")
	webhook := flag.String("webhook", "", "also POST warnings and critical alerts to this URL")
	once := flag.Bool("once", false, "process what is there and exit; status 3 if an alert was critical")
	flag.Parse()

	if *rpcURL == "" || !regexp.MustCompile(`^0x[0-9a-fA-F]{40}$`).MatchString(*address) {
		fmt.Fprintln(os.Stderr, "-rpc and -address are required")
		flag.Usage()
		os.Exit(exitError)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()

	w := watch.New(rpc.New(*rpcURL), *address, *from, *confirmations)
	pause := *interval
	for {
		alerts, err := w.Step(ctx)
		critical := report(ctx, alerts, *webhook)
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, "basilisk-watch:", err)
			pause = min(2*pause, 5*time.Minute)
		} else {
			pause = *interval
		}
		if *once {
			switch {
			case err != nil:
				os.Exit(exitError)
			case critical:
				os.Exit(exitCritical)
			}
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(pause):
		}
	}
}

func report(ctx context.Context, alerts []watch.Alert, webhook string) (critical bool) {
	for _, alert := range alerts {
		line, _ := json.Marshal(alert) // strings and numbers only, this cannot fail
		fmt.Println(string(line))
		critical = critical || alert.Severity == watch.Critical
		if webhook == "" || alert.Severity == watch.Info {
			continue
		}
		if err := post(ctx, webhook, line); err != nil {
			fmt.Fprintln(os.Stderr, "basilisk-watch: webhook:", err)
		}
	}
	return critical
}

func post(ctx context.Context, target string, body []byte) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(body))
	if err != nil {
		return errors.New("the URL is not valid")
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		var wrapped *url.Error // its text contains the URL, which is often a secret
		if errors.As(err, &wrapped) {
			return wrapped.Err
		}
		return err
	}
	res.Body.Close()
	if res.StatusCode >= 300 {
		return fmt.Errorf("HTTP status %d", res.StatusCode)
	}
	return nil
}
