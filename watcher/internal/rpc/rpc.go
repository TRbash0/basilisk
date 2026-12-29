// Package rpc is the small part of the Ethereum JSON-RPC interface that the watcher needs. It only reads.
package rpc

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const maxResponse = 64 << 20

type Client struct {
	url  string
	http *http.Client
}

func New(url string) *Client {
	return &Client{url: url, http: &http.Client{Timeout: 20 * time.Second}}
}

type Block struct {
	Number uint64
	Time   uint64
	Hash   string
}

type Log struct {
	Topics    []string
	Data      []byte
	Block     uint64
	BlockHash string
	Tx        string
}

func (c *Client) Head(ctx context.Context) (uint64, error) {
	var raw string
	if err := c.call(ctx, "eth_blockNumber", &raw); err != nil {
		return 0, err
	}
	return parseUint(raw)
}

func (c *Client) Block(ctx context.Context, number uint64) (Block, error) {
	var raw *struct{ Number, Timestamp, Hash string }
	if err := c.call(ctx, "eth_getBlockByNumber", &raw, quantity(number), false); err != nil {
		return Block{}, err
	}
	if raw == nil {
		return Block{}, fmt.Errorf("the node does not have block %d", number)
	}
	at, err := parseUint(raw.Timestamp)
	return Block{Number: number, Time: at, Hash: raw.Hash}, err
}

func (c *Client) Logs(ctx context.Context, address string, from, to uint64) ([]Log, error) {
	var raw []struct {
		Topics                                        []string
		Data, BlockNumber, BlockHash, TransactionHash string
	}
	filter := map[string]string{"address": address, "fromBlock": quantity(from), "toBlock": quantity(to)}
	if err := c.call(ctx, "eth_getLogs", &raw, filter); err != nil {
		return nil, err
	}
	logs := make([]Log, len(raw))
	for i, r := range raw {
		block, err := parseUint(r.BlockNumber)
		if err != nil {
			return nil, err
		}
		data, err := decodeHex(r.Data)
		if err != nil {
			return nil, err
		}
		logs[i] = Log{Topics: r.Topics, Data: data, Block: block, BlockHash: r.BlockHash, Tx: r.TransactionHash}
	}
	return logs, nil
}

// Call runs a view function at the end of the given block.
func (c *Client) Call(ctx context.Context, to, data string, block uint64) ([]byte, error) {
	var raw string
	if err := c.call(ctx, "eth_call", &raw, map[string]string{"to": to, "data": data}, quantity(block)); err != nil {
		return nil, err
	}
	return decodeHex(raw)
}

func (c *Client) call(ctx context.Context, method string, out any, params ...any) error {
	if params == nil {
		params = []any{}
	}
	body, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url, bytes.NewReader(body))
	if err != nil {
		return errors.New("the RPC URL is not valid")
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("%s: %w", method, withoutURL(err))
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, maxResponse))
	if err != nil {
		return fmt.Errorf("%s: %w", method, withoutURL(err))
	}
	var reply struct {
		Result json.RawMessage
		Error  *struct {
			Code    int
			Message string
		}
	}
	if err := json.Unmarshal(raw, &reply); err != nil {
		return fmt.Errorf("%s: HTTP status %d, and the answer is not JSON", method, res.StatusCode)
	}
	if reply.Error != nil {
		return fmt.Errorf("%s: %s (code %d)", method, reply.Error.Message, reply.Error.Code)
	}
	if err := json.Unmarshal(reply.Result, out); err != nil {
		return fmt.Errorf("%s: unexpected answer: %w", method, err)
	}
	return nil
}

// withoutURL drops the URL that net/http puts into its errors. RPC URLs often contain an API key.
func withoutURL(err error) error {
	var wrapped *url.Error
	if errors.As(err, &wrapped) {
		return wrapped.Err
	}
	return err
}

func quantity(n uint64) string { return "0x" + strconv.FormatUint(n, 16) }

func parseUint(s string) (uint64, error) {
	n, err := strconv.ParseUint(strings.TrimPrefix(s, "0x"), 16, 64)
	if err != nil {
		return 0, fmt.Errorf("not a quantity: %q", s)
	}
	return n, nil
}

func decodeHex(s string) ([]byte, error) { return hex.DecodeString(strings.TrimPrefix(s, "0x")) }
