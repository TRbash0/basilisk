package rpc

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func serve(t *testing.T, reply string) (*Client, *string) {
	t.Helper()
	var body string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		body = string(raw)
		io.WriteString(w, reply)
	}))
	t.Cleanup(server.Close)
	return New(server.URL), &body
}

func TestRequestAndDecoding(t *testing.T) {
	client, body := serve(t, `{"result":[{"topics":["0xaa"],"data":"0x0102","blockNumber":"0x10","blockHash":"0xb","transactionHash":"0xc"}]}`)
	logs, err := client.Logs(context.Background(), "0xabc", 1, 16)
	if err != nil {
		t.Fatal(err)
	}
	if len(logs) != 1 || logs[0].Block != 16 || logs[0].Tx != "0xc" || string(logs[0].Data) != "\x01\x02" {
		t.Fatalf("got %+v", logs)
	}
	var sent struct {
		Method string
		Params []map[string]string
	}
	if err := json.Unmarshal([]byte(*body), &sent); err != nil {
		t.Fatal(err)
	}
	if sent.Method != "eth_getLogs" || sent.Params[0]["fromBlock"] != "0x1" || sent.Params[0]["toBlock"] != "0x10" {
		t.Fatalf("sent %s", *body)
	}
}

func TestErrors(t *testing.T) {
	for name, reply := range map[string]string{
		"rpc error":     `{"error":{"code":-32000,"message":"limit exceeded"}}`,
		"not json":      `<html>`,
		"missing block": `{"result":null}`,
		"bad quantity":  `{"result":{"number":"0x1","timestamp":"soon","hash":"0x"}}`,
	} {
		client, _ := serve(t, reply)
		if _, err := client.Block(context.Background(), 1); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}

func TestErrorsDoNotLeakTheURL(t *testing.T) {
	_, err := New("http://127.0.0.1:1/v2/secret-key").Head(context.Background())
	if err == nil || strings.Contains(err.Error(), "secret-key") {
		t.Fatalf("got %v", err)
	}
}
