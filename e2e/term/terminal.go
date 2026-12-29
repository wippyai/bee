package term

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"github.com/creack/pty"
	"github.com/wippyai/tty/vt"
)

const (
	// historyFrames bounds the committed frames kept for waits and failure reports.
	historyFrames = 48
	// syncBound is how long a synchronized update may stay open before the
	// frame under it is committed as torn.
	syncBound = time.Second
	// drainBound is how long output is read after the child exits while
	// another process still holds the terminal.
	drainBound = 500 * time.Millisecond
)

var syncBegin = []byte("\x1b[?2026h")

// Size is a terminal size in cells.
type Size struct{ Cols, Rows int }

func (s Size) String() string { return fmt.Sprintf("%dx%d", s.Cols, s.Rows) }

// Options describe the child of a terminal. Env is the complete environment.
type Options struct {
	Path string
	Args []string
	Dir  string
	Env  []string
	Size Size
}

// Terminal runs one child on a PTY and keeps its screen.
type Terminal struct {
	mu      sync.Mutex
	emu     *vt.Terminal
	ptmx    *os.File
	cmd     *exec.Cmd
	out     outbox
	capture *bytes.Buffer

	frame   Snapshot
	history []Snapshot
	waiters map[*waiter]struct{}
	dirty   bool
	syncing *time.Timer

	ended   bool
	exitErr error
	done    chan struct{}
}

// newTerminal is a terminal with no child yet: an emulator, its waits and the
// queue of its writer.
func newTerminal(size Size) *Terminal {
	t := &Terminal{waiters: map[*waiter]struct{}{}, done: make(chan struct{})}
	t.out.cond = sync.NewCond(&t.out.mu)
	t.emu = vt.New(vt.Options{Cols: size.Cols, Rows: size.Rows, Reply: t.reply})
	t.frame = capture(t.emu)
	return t
}

// Replay returns the frame a terminal of size shows after output.
func Replay(size Size, output []byte) Snapshot {
	t := newTerminal(size)
	t.feed(output)
	return t.Screen()
}

// Start runs the child described by opts on a new PTY.
func Start(opts Options) (*Terminal, error) {
	if opts.Size.Cols <= 0 || opts.Size.Rows <= 0 {
		return nil, errors.New("term: a positive size is required")
	}
	t := newTerminal(opts.Size)
	t.cmd = exec.Command(opts.Path, opts.Args...)
	t.cmd.Dir, t.cmd.Env = opts.Dir, opts.Env
	if t.cmd.Env == nil {
		t.cmd.Env = []string{}
	}
	ptmx, err := pty.StartWithSize(t.cmd, &pty.Winsize{Cols: uint16(opts.Size.Cols), Rows: uint16(opts.Size.Rows)})
	if err != nil {
		return nil, fmt.Errorf("term: start %s: %w", opts.Path, err)
	}
	t.ptmx = ptmx
	read := make(chan struct{})
	go t.out.drain(ptmx)
	go func() {
		defer close(read)
		t.read()
	}()
	go t.reap(read)
	return t, nil
}

// reply receives what the emulator sends to the child: an encoded input event
// while one is being captured, otherwise an answer to a query. t.mu is held.
func (t *Terminal) reply(data []byte) {
	if t.capture != nil {
		t.capture.Write(data)
		return
	}
	t.out.push(append([]byte(nil), data...))
}

func (t *Terminal) read() {
	buf := make([]byte, 32<<10)
	for {
		n, err := t.ptmx.Read(buf)
		if n > 0 {
			t.feed(buf[:n])
		}
		if err != nil {
			return
		}
	}
}

// feed writes one read to the emulator in segments that each start at an
// escape, so that the end of every synchronized update is observed. A read
// boundary does not define a frame.
func (t *Terminal) feed(data []byte) {
	t.mu.Lock()
	defer t.mu.Unlock()
	for len(data) > 0 {
		end := len(data)
		if i := bytes.IndexByte(data[1:], 0x1b); i >= 0 {
			end = i + 1
		}
		segment := data[:end]
		data = data[end:]
		was := t.emu.Modes().SynchronizedOutput
		if !was && t.dirty && bytes.HasPrefix(segment, syncBegin) {
			t.commit()
		}
		_, _ = t.emu.Write(segment)
		t.dirty = true
		now := t.emu.Modes().SynchronizedOutput
		switch {
		case now && !was:
			t.arm()
		case was && !now:
			t.disarm()
			t.commit()
		}
	}
	if t.dirty && !t.emu.Modes().SynchronizedOutput {
		t.commit()
	}
}

func (t *Terminal) arm() {
	t.disarm()
	var timer *time.Timer
	timer = time.AfterFunc(syncBound, func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		if t.syncing != timer || !t.emu.Modes().SynchronizedOutput {
			return
		}
		t.publish(true)
	})
	t.syncing = timer
}

func (t *Terminal) disarm() {
	if t.syncing != nil {
		t.syncing.Stop()
		t.syncing = nil
	}
}

// commit publishes the screen of a completed update. t.mu is held.
func (t *Terminal) commit() { t.publish(false) }

// publish makes the screen the next frame and offers it to every wait. t.mu is
// held.
func (t *Terminal) publish(torn bool) {
	next := capture(t.emu)
	next.Generation, next.Torn = t.frame.Generation+1, torn
	t.frame = next
	t.dirty = false
	t.history = append(t.history, next)
	if len(t.history) > historyFrames {
		t.history = append(t.history[:0:0], t.history[len(t.history)-historyFrames:]...)
	}
	for w := range t.waiters {
		if w.observe(next) {
			delete(t.waiters, w)
			w.done <- nil
		}
	}
}

func (t *Terminal) reap(read <-chan struct{}) {
	err := t.cmd.Wait()
	timer := time.NewTimer(drainBound)
	defer timer.Stop()
	select {
	case <-read:
	case <-timer.C:
	}
	t.out.close()
	_ = t.ptmx.Close()
	<-read
	t.mu.Lock()
	defer t.mu.Unlock()
	t.disarm()
	if t.dirty {
		t.commit()
	}
	t.ended, t.exitErr = true, err
	for w := range t.waiters {
		delete(t.waiters, w)
		w.done <- ErrExited
	}
	close(t.done)
}

// Screen returns the last committed frame.
func (t *Terminal) Screen() Snapshot {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.frame
}

// History returns the most recent committed frames, oldest first.
func (t *Terminal) History() []Snapshot {
	t.mu.Lock()
	defer t.mu.Unlock()
	return append([]Snapshot(nil), t.history...)
}

// Pid is the process id of the child.
func (t *Terminal) Pid() int { return t.cmd.Process.Pid }

// Done closes once the child has exited and its output is read.
func (t *Terminal) Done() <-chan struct{} { return t.done }

// Wait blocks until the child exits and returns its exit code; a signal
// reports -1.
func (t *Terminal) Wait(ctx context.Context) (int, error) {
	select {
	case <-t.done:
	case <-ctx.Done():
		return 0, fmt.Errorf("term: the child has not exited: %w", ctx.Err())
	}
	return t.cmd.ProcessState.ExitCode(), nil
}

// Close ends the child's process group and waits for it: SIGTERM, then
// SIGKILL when ctx expires.
func (t *Terminal) Close(ctx context.Context) error {
	select {
	case <-t.done:
		return nil
	default:
	}
	_ = syscall.Kill(-t.cmd.Process.Pid, syscall.SIGTERM)
	select {
	case <-t.done:
		return nil
	case <-ctx.Done():
	}
	_ = syscall.Kill(-t.cmd.Process.Pid, syscall.SIGKILL)
	<-t.done
	return fmt.Errorf("term: the child ignored SIGTERM: %w", ctx.Err())
}

// outbox is the single writer of the PTY: query answers and test input leave
// in the order they are queued.
type outbox struct {
	mu     sync.Mutex
	cond   *sync.Cond
	chunks [][]byte
	closed bool
}

func (o *outbox) push(data []byte) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if !o.closed {
		o.chunks = append(o.chunks, data)
		o.cond.Signal()
	}
}

func (o *outbox) close() {
	o.mu.Lock()
	o.closed = true
	o.mu.Unlock()
	o.cond.Broadcast()
}

func (o *outbox) drain(w *os.File) {
	for {
		o.mu.Lock()
		for len(o.chunks) == 0 && !o.closed {
			o.cond.Wait()
		}
		if len(o.chunks) == 0 {
			o.mu.Unlock()
			return
		}
		data := o.chunks[0]
		o.chunks = o.chunks[1:]
		o.mu.Unlock()
		if _, err := w.Write(data); err != nil {
			o.close()
			return
		}
	}
}
