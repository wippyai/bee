// SPDX-License-Identifier: MIT

// Package mcpserve bridges an MCP client speaking JSON-RPC lines on stdio to
// the gateway's MCP endpoint of the Bee node running in one folder. The node
// publishes its current gateway endpoint in its state directory; the bridge
// resolves it for every request, so a node that restarted on another port is
// reached by the next request. The bridge holds no authority: the gateway
// authenticates the paired token and decides every call.
package mcpserve

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	// EndpointFile is the state-directory file holding the node's gateway endpoint.
	EndpointFile = "gateway.addr"
	// TokenVariable carries the paired client's gateway token.
	TokenVariable = "BEE_MCP_TOKEN"
	// MaxMessageBytes bounds one JSON-RPC message in either direction.
	MaxMessageBytes = 16 << 20
	dialTimeout     = time.Second
)

// JSON-RPC error codes the bridge reports.
const (
	codeParse       = -32700
	codeNotRunning  = -32001
	codeStarting    = -32002
	codeTokenDenied = -32003
	codeUnreachable = -32004
	codeMalformed   = -32005
)

// ErrNoEndpoint reports that no gateway endpoint is published.
var ErrNoEndpoint = errors.New("no gateway endpoint is published")

// Options select the node and the credential one bridge uses.
type Options struct {
	// State is the node's state directory.
	State string
	// Action is the paired client's gateway action.
	Action string
	// Token is the paired client's gateway token.
	Token string
	// Running reports whether a node owns State.
	Running func() (bool, error)
}

func validEndpoint(address string) error {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return fmt.Errorf("gateway endpoint %q is not host:port", address)
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("gateway endpoint %q is not a loopback address", address)
	}
	number, err := strconv.Atoi(port)
	if err != nil || number < 1 || number > 65535 || strconv.Itoa(number) != port {
		return fmt.Errorf("gateway endpoint %q has no valid port", address)
	}
	return nil
}

// Publish records the node's gateway endpoint in its state directory.
func Publish(state, address string) error {
	if err := validEndpoint(address); err != nil {
		return err
	}
	if err := os.MkdirAll(state, 0o700); err != nil {
		return err
	}
	pending, err := os.CreateTemp(state, ".gateway-")
	if err != nil {
		return err
	}
	_, err = pending.WriteString(address)
	if closed := pending.Close(); err == nil {
		err = closed
	}
	if err != nil {
		_ = os.Remove(pending.Name())
		return err
	}
	if err := os.Rename(pending.Name(), filepath.Join(state, EndpointFile)); err != nil {
		_ = os.Remove(pending.Name())
		return err
	}
	return nil
}

// Withdraw removes the published gateway endpoint.
func Withdraw(state string) error {
	err := os.Remove(filepath.Join(state, EndpointFile))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

// Lookup returns the published gateway endpoint.
func Lookup(state string) (string, error) {
	data, err := os.ReadFile(filepath.Join(state, EndpointFile))
	if errors.Is(err, os.ErrNotExist) {
		return "", ErrNoEndpoint
	}
	if err != nil {
		return "", err
	}
	address := strings.TrimSpace(string(data))
	if err := validEndpoint(address); err != nil {
		return "", err
	}
	return address, nil
}

type message struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
}

type bridge struct {
	options Options
	client  *http.Client
	logs    io.Writer
	out     io.Writer
	mu      sync.Mutex
}

// Serve reads JSON-RPC messages from in until it ends and writes the gateway's
// answers to out, one message per line. Everything else goes to logs.
func Serve(ctx context.Context, in io.Reader, out, logs io.Writer, options Options) error {
	b := &bridge{options: options, logs: logs, out: out, client: &http.Client{
		Transport: &http.Transport{
			Proxy:       nil,
			DialContext: (&net.Dialer{Timeout: dialTimeout}).DialContext,
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
	defer b.client.CloseIdleConnections()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var pending sync.WaitGroup
	reader := bufio.NewReaderSize(in, 64<<10)
	for {
		line, err := readLine(reader)
		if len(bytes.TrimSpace(line)) > 0 {
			pending.Add(1)
			go func(line []byte) {
				defer pending.Done()
				b.handle(ctx, line)
			}(line)
		}
		if err != nil {
			pending.Wait()
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

func readLine(reader *bufio.Reader) ([]byte, error) {
	var line []byte
	for {
		chunk, err := reader.ReadSlice('\n')
		line = append(line, chunk...)
		if len(line) > MaxMessageBytes {
			return nil, fmt.Errorf("mcp serve: message exceeds %d bytes", MaxMessageBytes)
		}
		if !errors.Is(err, bufio.ErrBufferFull) {
			return line, err
		}
	}
}

func (b *bridge) logf(format string, args ...any) {
	b.mu.Lock()
	defer b.mu.Unlock()
	_, _ = fmt.Fprintf(b.logs, "bee mcp serve: "+format+"\n", args...)
}

func (b *bridge) emit(data []byte) {
	var compact bytes.Buffer
	if err := json.Compact(&compact, data); err != nil {
		b.logf("gateway sent a message that is not JSON: %v", err)
		return
	}
	compact.WriteByte('\n')
	b.mu.Lock()
	defer b.mu.Unlock()
	_, _ = b.out.Write(compact.Bytes())
}

func (b *bridge) fault(id json.RawMessage, code int, text string) {
	b.logf("%s", text)
	if len(id) == 0 {
		return
	}
	reply, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": json.RawMessage(id), "error": map[string]any{"code": code, "message": text}})
	b.emit(reply)
}

func (b *bridge) handle(ctx context.Context, line []byte) {
	var call message
	if err := json.Unmarshal(line, &call); err != nil {
		reply, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": nil, "error": map[string]any{"code": codeParse, "message": "message is not JSON"}})
		b.emit(reply)
		return
	}
	id := call.ID
	if call.Method == "" {
		id = nil
	}
	if b.options.Token == "" {
		b.fault(id, codeTokenDenied, TokenVariable+" is not set; pair with bee mcp connect and pass its token in the environment")
		return
	}
	running, err := b.options.Running()
	if err != nil {
		b.fault(id, codeNotRunning, "cannot tell whether Bee runs in "+b.options.State+": "+err.Error())
		return
	}
	if !running {
		b.fault(id, codeNotRunning, "Bee is not running in "+b.options.State+"; start it there and retry")
		return
	}
	address, err := Lookup(b.options.State)
	if errors.Is(err, ErrNoEndpoint) {
		b.fault(id, codeStarting, "Bee is starting in "+b.options.State+" and its gateway is not listening yet")
		return
	}
	if err != nil {
		b.fault(id, codeUnreachable, "Bee's gateway endpoint is unusable: "+err.Error())
		return
	}
	b.forward(ctx, id, address, line)
}

func (b *bridge) forward(ctx context.Context, id json.RawMessage, address string, line []byte) {
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://"+address+"/mcp/"+b.options.Action, bytes.NewReader(line))
	if err != nil {
		b.fault(id, codeMalformed, "gateway request could not be created: "+err.Error())
		return
	}
	request.Header.Set("Authorization", "Bearer "+b.options.Token)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json, text/event-stream")
	response, err := b.client.Do(request)
	if err != nil {
		if ctx.Err() == nil {
			b.fault(id, codeUnreachable, "Bee's gateway at "+address+" is unreachable: "+err.Error())
		}
		return
	}
	defer response.Body.Close()
	switch {
	case response.StatusCode == http.StatusUnauthorized || response.StatusCode == http.StatusForbidden:
		b.fault(id, codeTokenDenied, "the gateway refused the token in "+TokenVariable+refusal(response.Body)+"; pair again with bee mcp connect")
	case strings.HasPrefix(response.Header.Get("Content-Type"), "text/event-stream"):
		b.events(response.Body)
	case response.StatusCode == http.StatusAccepted:
		return
	default:
		data, err := io.ReadAll(io.LimitReader(response.Body, MaxMessageBytes+1))
		if err != nil || len(data) > MaxMessageBytes {
			b.fault(id, codeUnreachable, "the gateway answer could not be read within its bound")
			return
		}
		if len(bytes.TrimSpace(data)) > 0 && json.Valid(data) && (response.StatusCode == http.StatusOK || bytes.Contains(data, []byte(`"error"`))) {
			b.emit(data)
			return
		}
		b.fault(id, codeUnreachable, "the gateway answered with status "+strconv.Itoa(response.StatusCode)+" and no JSON-RPC message")
	}
}

// refusal reads the reason a gateway refusal carries as a JSON-RPC error and
// returns it as ": reason", or "" when the answer names none.
func refusal(body io.Reader) string {
	data, err := io.ReadAll(io.LimitReader(body, MaxMessageBytes+1))
	if err != nil || len(data) > MaxMessageBytes {
		return ""
	}
	var answer struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal(data, &answer) != nil || strings.TrimSpace(answer.Error.Message) == "" {
		return ""
	}
	return ": " + strings.TrimSpace(answer.Error.Message)
}

// events forwards each server-sent event's data as one message.
func (b *bridge) events(body io.Reader) {
	reader := bufio.NewReaderSize(body, 64<<10)
	var data []byte
	flush := func() {
		if len(data) > 0 {
			b.emit(data)
			data = nil
		}
	}
	for {
		line, err := readLine(reader)
		text := strings.TrimRight(string(line), "\r\n")
		switch {
		case text == "":
			flush()
		case strings.HasPrefix(text, "data:"):
			if len(data) > 0 {
				data = append(data, '\n')
			}
			data = append(data, strings.TrimPrefix(strings.TrimPrefix(text, "data:"), " ")...)
		}
		if err != nil {
			flush()
			return
		}
	}
}
