// SPDX-License-Identifier: MIT

package mcpserve

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/stretchr/testify/require"
)

func alive() (bool, error)   { return true, nil }
func stopped() (bool, error) { return false, nil }

func options(t *testing.T, state string, check func() (bool, error)) Options {
	t.Helper()
	return Options{State: state, Action: "mcp.one", Token: "paired-token", Running: check}
}

func gateway(t *testing.T, handler http.HandlerFunc) (string, *httptest.Server) {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	return strings.TrimPrefix(server.URL, "http://"), server
}

func serve(t *testing.T, o Options, input string) ([]map[string]any, string) {
	t.Helper()
	var out, logs bytes.Buffer
	require.NoError(t, Serve(context.Background(), strings.NewReader(input), &out, &logs, o))
	var lines []map[string]any
	reader := bufio.NewReader(&out)
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			require.True(t, bytes.HasSuffix(line, []byte("\n")))
			var message map[string]any
			require.NoError(t, json.Unmarshal(line, &message), "stdout carries only protocol lines: %q", line)
			require.Equal(t, "2.0", message["jsonrpc"])
			lines = append(lines, message)
		}
		if err != nil {
			break
		}
	}
	return lines, logs.String()
}

func faultCode(t *testing.T, message map[string]any) (float64, string) {
	t.Helper()
	fault, ok := message["error"].(map[string]any)
	require.True(t, ok, "expected a JSON-RPC error: %v", message)
	return fault["code"].(float64), fault["message"].(string)
}

func TestForwardsARequestToTheCurrentGatewayWithTheToken(t *testing.T) {
	var path, authorization, contentType string
	var body []byte
	address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) {
		path, authorization, contentType = r.URL.Path, r.Header.Get("Authorization"), r.Header.Get("Content-Type")
		body, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, "{\n \"jsonrpc\":\"2.0\",\n \"id\":1,\n \"result\":{\"ok\":true}}")
	})
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`+"\n")
	require.Equal(t, "/mcp/mcp.one", path)
	require.Equal(t, "Bearer paired-token", authorization)
	require.Equal(t, "application/json", contentType)
	require.JSONEq(t, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`, string(body))
	require.Len(t, lines, 1)
	require.Equal(t, map[string]any{"ok": true}, lines[0]["result"])
}

func TestAcceptedNotificationsProduceNoOutput(t *testing.T) {
	address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusAccepted) })
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","method":"notifications/initialized"}`+"\n")
	require.Empty(t, lines)
}

func TestEachRequestUsesTheEndpointPublishedNow(t *testing.T) {
	reply := func(name string) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"from":"`+name+`"}}`)
		}
	}
	first, _ := gateway(t, reply("first"))
	second, _ := gateway(t, reply("second"))
	state := t.TempDir()
	require.NoError(t, Publish(state, first))
	reader, writer := io.Pipe()
	var out, logs syncBuffer
	done := make(chan error, 1)
	go func() { done <- Serve(context.Background(), reader, &out, &logs, options(t, state, alive)) }()
	_, err := io.WriteString(writer, `{"jsonrpc":"2.0","id":1,"method":"ping"}`+"\n")
	require.NoError(t, err)
	out.waitLines(t, 1)
	require.NoError(t, Publish(state, second))
	_, err = io.WriteString(writer, `{"jsonrpc":"2.0","id":1,"method":"ping"}`+"\n")
	require.NoError(t, err)
	out.waitLines(t, 2)
	require.NoError(t, writer.Close())
	require.NoError(t, <-done)
	lines := out.lines()
	require.Contains(t, lines[0], `"first"`)
	require.Contains(t, lines[1], `"second"`)
}

type syncBuffer struct {
	mu   sync.Mutex
	data bytes.Buffer
	wake chan struct{}
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	n, err := b.data.Write(p)
	if b.wake != nil {
		select {
		case b.wake <- struct{}{}:
		default:
		}
	}
	return n, err
}

func (b *syncBuffer) lines() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	text := strings.TrimSuffix(b.data.String(), "\n")
	if text == "" {
		return nil
	}
	return strings.Split(text, "\n")
}

func (b *syncBuffer) waitLines(t *testing.T, count int) {
	t.Helper()
	b.mu.Lock()
	if b.wake == nil {
		b.wake = make(chan struct{}, 16)
	}
	wake := b.wake
	b.mu.Unlock()
	for len(b.lines()) < count {
		<-wake
	}
}

func TestAStoppedBeeAnswersEveryRequestWithAnError(t *testing.T) {
	state := t.TempDir()
	lines, _ := serve(t, options(t, state, stopped), `{"jsonrpc":"2.0","id":"a","method":"tools/list"}`+"\n"+`{"jsonrpc":"2.0","method":"notifications/initialized"}`+"\n")
	require.Len(t, lines, 1)
	require.Equal(t, "a", lines[0]["id"])
	_, message := faultCode(t, lines[0])
	require.Contains(t, message, "not running")
	require.Contains(t, message, state)
}

func TestARunningBeeWithoutAGatewayEndpointIsStarting(t *testing.T) {
	lines, _ := serve(t, options(t, t.TempDir(), alive), `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`+"\n")
	require.Len(t, lines, 1)
	_, message := faultCode(t, lines[0])
	require.Contains(t, message, "starting")
}

func TestAnUnreachableGatewayIsReportedNotHung(t *testing.T) {
	address, server := gateway(t, func(w http.ResponseWriter, r *http.Request) {})
	server.Close()
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","id":3,"method":"tools/list"}`+"\n")
	require.Len(t, lines, 1)
	_, message := faultCode(t, lines[0])
	require.Contains(t, message, "gateway")
}

func TestARefusedTokenIsReported(t *testing.T) {
	for _, status := range []int{http.StatusUnauthorized, http.StatusForbidden} {
		address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(status) })
		state := t.TempDir()
		require.NoError(t, Publish(state, address))
		lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","id":4,"method":"tools/list"}`+"\n")
		require.Len(t, lines, 1)
		require.Equal(t, float64(4), lines[0]["id"])
		_, message := faultCode(t, lines[0])
		require.Contains(t, message, "token")
		require.Contains(t, message, "bee mcp connect")
	}
}

func TestARefusedTokenNamesTheGatewayReason(t *testing.T) {
	address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"token is bound to another action"}}`)
	})
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","id":6,"method":"tools/list"}`+"\n")
	require.Len(t, lines, 1)
	require.Equal(t, float64(6), lines[0]["id"])
	code, message := faultCode(t, lines[0])
	require.Equal(t, float64(codeTokenDenied), code)
	require.Contains(t, message, "token is bound to another action")
	require.Contains(t, message, "bee mcp connect")
}

func TestAGatewayFailureBodyPassesThrough(t *testing.T) {
	address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":5,"error":{"code":-32600,"message":"bad shape"}}`)
	})
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","id":5,"method":"x"}`+"\n")
	code, message := faultCode(t, lines[0])
	require.Equal(t, float64(-32600), code)
	require.Equal(t, "bad shape", message)
}

func TestAMissingTokenIsReportedPerRequest(t *testing.T) {
	address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) { t.Fatal("no request without a token") })
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	o := options(t, state, alive)
	o.Token = ""
	lines, _ := serve(t, o, `{"jsonrpc":"2.0","id":6,"method":"tools/list"}`+"\n")
	_, message := faultCode(t, lines[0])
	require.Contains(t, message, "BEE_MCP_TOKEN")
}

func TestServerSentEventsReachTheClient(t *testing.T) {
	address, _ := gateway(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n")
		_, _ = io.WriteString(w, "data: {\"jsonrpc\":\"2.0\",\ndata: \"id\":7,\"result\":{}}\n\n")
	})
	state := t.TempDir()
	require.NoError(t, Publish(state, address))
	lines, _ := serve(t, options(t, state, alive), `{"jsonrpc":"2.0","id":7,"method":"tools/call"}`+"\n")
	require.Len(t, lines, 2)
	require.Equal(t, "notifications/tools/list_changed", lines[0]["method"])
	require.Equal(t, float64(7), lines[1]["id"])
}

func TestUnparsableInputGetsAParseError(t *testing.T) {
	lines, _ := serve(t, options(t, t.TempDir(), alive), "not json\n")
	require.Len(t, lines, 1)
	code, _ := faultCode(t, lines[0])
	require.Equal(t, float64(-32700), code)
	require.Nil(t, lines[0]["id"])
}

func TestLogsGoToTheLogWriter(t *testing.T) {
	_, logs := serve(t, options(t, t.TempDir(), stopped), `{"jsonrpc":"2.0","id":1,"method":"ping"}`+"\n")
	require.Contains(t, logs, "not running")
}

func TestEndpointFileRoundTripsLoopbackOnly(t *testing.T) {
	state := t.TempDir()
	_, err := Lookup(state)
	require.ErrorIs(t, err, ErrNoEndpoint)
	require.NoError(t, Publish(state, "127.0.0.1:4242"))
	address, err := Lookup(state)
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1:4242", address)
	require.NoError(t, Withdraw(state))
	require.NoError(t, Withdraw(state))
	_, err = Lookup(state)
	require.ErrorIs(t, err, ErrNoEndpoint)
	for _, bad := range []string{"", "gateway.invalid:80", "203.0.113.5:80", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:99999", "127.0.0.1:80/path"} {
		require.Error(t, Publish(state, bad), bad)
	}
}
