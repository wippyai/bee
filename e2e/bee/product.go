package bee

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"

	"github.com/wippyai/bee/e2e/term"
)

// Display is `bee` in a terminal.
type Display struct {
	*term.Terminal
}

// Display starts `bee` with args in the project folder on a terminal of size.
func (r *Run) Display(size term.Size, args ...string) (*Display, error) {
	return r.DisplayIn(r.Project, size, args...)
}

// DisplayIn starts `bee` in folder, which lies in the run directory.
func (r *Run) DisplayIn(folder string, size term.Size, args ...string) (*Display, error) {
	return r.DisplayBinary(r.Binary, folder, size, args...)
}

// DisplayBinary starts another Bee binary, such as a previous release, as
// DisplayIn starts the one under test.
func (r *Run) DisplayBinary(binary, folder string, size term.Size, args ...string) (*Display, error) {
	if !strings.HasPrefix(folder, r.Dir+string(filepath.Separator)) {
		return nil, fmt.Errorf("folder %s is outside the run directory", folder)
	}
	t, err := term.Start(term.Options{Path: binary, Args: args, Dir: folder, Env: r.Env(), Size: size})
	if err != nil {
		return nil, err
	}
	d := &Display{Terminal: t}
	r.displays = append(r.displays, d)
	return d, nil
}

// Quit presses Ctrl+Q and waits for a clean exit.
func (d *Display) Quit(ctx context.Context) error {
	if _, err := d.Key("ctrl+q"); err != nil {
		return err
	}
	code, err := d.Wait(ctx)
	if err != nil {
		return fmt.Errorf("after Ctrl+Q: %w\n%s", err, term.Redact(d.Screen().Text()))
	}
	if code != 0 {
		return fmt.Errorf("Ctrl+Q ended bee with exit code %d\n%s", code, term.Redact(d.Screen().Text()))
	}
	return nil
}

// HiveInit runs `bee hive init` in the project folder. A node and a display of
// one folder reach each other only within a hive.
func (r *Run) HiveInit(ctx context.Context) error {
	cmd := exec.CommandContext(ctx, r.Binary, "hive", "init")
	cmd.Dir, cmd.Env = r.Project, r.Env()
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("bee hive init: %w: %s", err, term.Redact(string(out)))
	}
	return nil
}

// Node is a headless `bee node`, whose output goes to the run's logs.
type Node struct {
	cmd    *exec.Cmd
	done   chan struct{}
	err    error
	mu     sync.Mutex
	lines  []string
	listen []chan struct{}
}

// Node starts `bee node` in the project folder.
func (r *Run) Node() (*Node, error) {
	logs := r.path("logs")
	if err := os.MkdirAll(logs, 0o755); err != nil {
		return nil, err
	}
	log, err := os.OpenFile(filepath.Join(logs, "node.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return nil, err
	}
	n := &Node{cmd: exec.Command(r.Binary, "node"), done: make(chan struct{})}
	n.cmd.Dir, n.cmd.Env = r.Project, r.Env()
	n.cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	reader, writer, err := os.Pipe()
	if err != nil {
		log.Close()
		return nil, err
	}
	n.cmd.Stdout, n.cmd.Stderr = writer, writer
	if err := n.cmd.Start(); err != nil {
		log.Close()
		reader.Close()
		writer.Close()
		return nil, err
	}
	writer.Close()
	read := make(chan struct{})
	go func() {
		defer close(read)
		defer log.Close()
		defer reader.Close()
		scanner := bufio.NewScanner(io.TeeReader(reader, log))
		scanner.Buffer(make([]byte, 64<<10), 1<<20)
		for scanner.Scan() {
			n.mu.Lock()
			n.lines = append(n.lines, scanner.Text())
			for _, ch := range n.listen {
				select {
				case ch <- struct{}{}:
				default:
				}
			}
			n.mu.Unlock()
		}
		_, _ = io.Copy(log, reader)
	}()
	go func() {
		n.err = n.cmd.Wait()
		// Children of the node may hold the pipe open past its exit.
		close(n.done)
		<-read
	}()
	r.nodes = append(r.nodes, n)
	return n, nil
}

// WaitLine blocks until the node prints a line containing needle.
func (n *Node) WaitLine(ctx context.Context, needle string) (string, error) {
	printed := make(chan struct{}, 1)
	n.mu.Lock()
	n.listen = append(n.listen, printed)
	n.mu.Unlock()
	for seen := 0; ; {
		n.mu.Lock()
		for ; seen < len(n.lines); seen++ {
			if strings.Contains(n.lines[seen], needle) {
				line := n.lines[seen]
				n.mu.Unlock()
				return line, nil
			}
		}
		n.mu.Unlock()
		select {
		case <-printed:
		case <-n.done:
			return "", fmt.Errorf("the node exited before printing %q: %v", needle, n.err)
		case <-ctx.Done():
			return "", fmt.Errorf("waiting for the node to print %q: %w", needle, ctx.Err())
		}
	}
}

// Stop interrupts the node and waits for it, killing it when ctx expires.
func (n *Node) Stop(ctx context.Context) error {
	select {
	case <-n.done:
		return nil
	default:
	}
	_ = n.cmd.Process.Signal(syscall.SIGINT)
	select {
	case <-n.done:
		return nil
	case <-ctx.Done():
	}
	_ = syscall.Kill(-n.cmd.Process.Pid, syscall.SIGKILL)
	<-n.done
	return errors.New("the node did not stop on interrupt")
}
