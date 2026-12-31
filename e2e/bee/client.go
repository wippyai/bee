package bee

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"syscall"

	"github.com/wippyai/bee/e2e/term"
)

// Pairing is a running `bee mcp connect`, which waits for the person's answer
// in Needs you.
type Pairing struct {
	run      *Run
	name     string
	cmd      *exec.Cmd
	asked    chan struct{}
	done     chan struct{}
	err      error
	mu       sync.Mutex
	output   strings.Builder
	askedAll sync.Once
}

// Pair starts `bee mcp connect --name name` in the project folder and returns
// once it asks for the person. The folder has a running Bee in a hive. The
// command's output holds the token and stays in memory.
func (r *Run) Pair(ctx context.Context, name string) (*Pairing, error) {
	p := &Pairing{run: r, name: name, asked: make(chan struct{}), done: make(chan struct{})}
	p.cmd = exec.Command(r.Binary, "mcp", "connect", "--name", name)
	p.cmd.Dir, p.cmd.Env = r.Project, r.Env()
	p.cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	out, err := p.cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	p.cmd.Stderr = p.cmd.Stdout
	if err := p.cmd.Start(); err != nil {
		return nil, err
	}
	r.pairings = append(r.pairings, p)
	go func() {
		scanner := bufio.NewScanner(out)
		scanner.Buffer(make([]byte, 64<<10), 1<<20)
		for scanner.Scan() {
			p.mu.Lock()
			p.output.WriteString(scanner.Text() + "\n")
			p.mu.Unlock()
			if strings.HasPrefix(scanner.Text(), "Needs you: approve") {
				p.askedAll.Do(func() { close(p.asked) })
			}
		}
		p.err = p.cmd.Wait()
		close(p.done)
	}()
	select {
	case <-p.asked:
		return p, nil
	case <-p.done:
		return nil, fmt.Errorf("bee mcp connect ended without asking: %v: %s", p.err, p.text())
	case <-ctx.Done():
		return nil, fmt.Errorf("bee mcp connect has not asked: %w: %s", ctx.Err(), p.text())
	}
}

// text is the command's output without secrets.
func (p *Pairing) text() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return term.Redact(p.output.String())
}

func (p *Pairing) stop() {
	select {
	case <-p.done:
	default:
		_ = syscall.Kill(-p.cmd.Process.Pid, syscall.SIGKILL)
		<-p.done
	}
}

var (
	pairedToken  = regexp.MustCompile(`export BEE_MCP_TOKEN='([^']+)'`)
	pairedConfig = regexp.MustCompile("(?s)```json\n(.*?)\n```")
)

// Client is an outside MCP client of the node, speaking JSON-RPC to
// `bee mcp serve` as the configuration `bee mcp connect` prints does.
type Client struct {
	run  *Run
	name string
	// args and token are what the printed configuration gives a client.
	args  []string
	token string
	cmd   *exec.Cmd
	in    io.WriteCloser
	mu    sync.Mutex
	next  int
	wait  map[int]chan reply
	ended chan struct{}
	stop  sync.Once
}

type reply struct {
	Result json.RawMessage `json:"result"`
	Error  *struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

// Client waits for the pairing's approval, starts the server its configuration
// names and initializes the connection.
func (p *Pairing) Client(ctx context.Context) (*Client, error) {
	select {
	case <-p.done:
	case <-ctx.Done():
		return nil, fmt.Errorf("bee mcp connect has not ended: %w: %s", ctx.Err(), p.text())
	}
	if p.err != nil {
		return nil, fmt.Errorf("bee mcp connect: %w: %s", p.err, p.text())
	}
	p.mu.Lock()
	output := p.output.String()
	p.mu.Unlock()
	token, config := pairedToken.FindStringSubmatch(output), pairedConfig.FindStringSubmatch(output)
	if token == nil || config == nil {
		return nil, fmt.Errorf("bee mcp connect printed no configuration: %s", p.text())
	}
	var parsed struct {
		Servers map[string]struct {
			Command string   `json:"command"`
			Args    []string `json:"args"`
		} `json:"mcpServers"`
	}
	if err := json.Unmarshal([]byte(config[1]), &parsed); err != nil {
		return nil, fmt.Errorf("the .mcp.json configuration: %w", err)
	}
	server, ok := parsed.Servers["bee"]
	if !ok || server.Command != "bee" {
		return nil, errors.New("the .mcp.json configuration names no bee server")
	}
	return p.run.connect(ctx, p.name, server.Args, token[1])
}

// Reconnect starts the server again with the configuration and token the client
// holds, as a client does after Bee restarts or is replaced.
func (c *Client) Reconnect(ctx context.Context) (*Client, error) {
	c.Close()
	return c.run.connect(ctx, c.name, c.args, c.token)
}

func (r *Run) connect(ctx context.Context, name string, args []string, token string) (*Client, error) {
	c := &Client{run: r, name: name, args: args, token: token, wait: map[int]chan reply{}, ended: make(chan struct{})}
	c.cmd = exec.Command(r.Binary, args...)
	c.cmd.Dir = r.Project
	c.cmd.Env = append(r.Env(), "BEE_MCP_TOKEN="+token)
	c.cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	in, err := c.cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, err := c.cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := c.cmd.Start(); err != nil {
		return nil, err
	}
	c.in = in
	r.clients = append(r.clients, c)
	go c.read(out)
	_, err = c.request(ctx, "initialize", map[string]any{"protocolVersion": "2025-06-18", "capabilities": map[string]any{},
		"clientInfo": map[string]any{"name": name, "version": "1"}})
	if err != nil {
		return nil, err
	}
	return c, c.write(map[string]any{"jsonrpc": "2.0", "method": "notifications/initialized"})
}

func (c *Client) read(out io.Reader) {
	scanner := bufio.NewScanner(out)
	scanner.Buffer(make([]byte, 64<<10), 16<<20)
	for scanner.Scan() {
		var message struct {
			ID *int `json:"id"`
			reply
		}
		if json.Unmarshal(scanner.Bytes(), &message) != nil || message.ID == nil {
			continue
		}
		c.mu.Lock()
		ch := c.wait[*message.ID]
		delete(c.wait, *message.ID)
		c.mu.Unlock()
		if ch != nil {
			ch <- message.reply
		}
	}
	_ = c.cmd.Wait()
	close(c.ended)
}

func (c *Client) write(message any) error {
	raw, err := json.Marshal(message)
	if err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	_, err = c.in.Write(append(raw, '\n'))
	return err
}

func (c *Client) request(ctx context.Context, method string, params any) (json.RawMessage, error) {
	ch := make(chan reply, 1)
	c.mu.Lock()
	c.next++
	id := c.next
	c.wait[id] = ch
	c.mu.Unlock()
	if err := c.write(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params}); err != nil {
		return nil, err
	}
	select {
	case r := <-ch:
		if r.Error != nil {
			return nil, fmt.Errorf("%s: %d %s", method, r.Error.Code, term.Redact(r.Error.Message))
		}
		return r.Result, nil
	case <-c.ended:
		return nil, fmt.Errorf("%s: bee mcp serve exited", method)
	case <-ctx.Done():
		return nil, fmt.Errorf("%s: no answer: %w", method, ctx.Err())
	}
}

// Tools are the names of the tools the client is offered.
func (c *Client) Tools(ctx context.Context) ([]string, error) {
	raw, err := c.request(ctx, "tools/list", map[string]any{})
	if err != nil {
		return nil, err
	}
	var listed struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(raw, &listed); err != nil {
		return nil, err
	}
	names := make([]string, len(listed.Tools))
	for i, tool := range listed.Tools {
		names[i] = tool.Name
	}
	return names, nil
}

// Result is what a tool call answered.
type Result struct {
	// Text is the text content of the answer.
	Text string
	// Value is the structured content, or the text decoded as JSON.
	Value  map[string]any
	Failed bool
}

// Call runs a tool. A tool that reports failure is an error that carries its
// text.
func (c *Client) Call(ctx context.Context, name string, arguments map[string]any) (Result, error) {
	raw, err := c.request(ctx, "tools/call", map[string]any{"name": name, "arguments": arguments})
	if err != nil {
		return Result{}, err
	}
	var answer struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		Structured map[string]any `json:"structuredContent"`
		IsError    bool           `json:"isError"`
	}
	if err := json.Unmarshal(raw, &answer); err != nil {
		return Result{}, err
	}
	result := Result{Value: answer.Structured, Failed: answer.IsError}
	for _, content := range answer.Content {
		result.Text += content.Text
	}
	if result.Value == nil {
		_ = json.Unmarshal([]byte(result.Text), &result.Value)
	}
	if result.Failed || result.Value["ok"] == false {
		result.Failed = true
		return result, fmt.Errorf("tool %s failed: %s", name, term.Redact(result.Text))
	}
	return result, nil
}

// Close ends the server process.
func (c *Client) Close() {
	c.stop.Do(func() {
		_ = c.in.Close()
		select {
		case <-c.ended:
		default:
			_ = syscall.Kill(-c.cmd.Process.Pid, syscall.SIGKILL)
			<-c.ended
		}
	})
}
