package term

import (
	"context"
	"errors"
	"fmt"
	"strings"
)

// ErrExited ends a wait whose child exits before the predicate holds.
var ErrExited = errors.New("term: the child exited")

// Predicate is a condition on a frame. Check reports whether it holds and what
// it saw, which a failed wait reports.
type Predicate struct {
	Name  string
	Check func(Snapshot) (bool, string)
}

// HasText holds when needle appears within a row.
func HasText(needle string) Predicate {
	return Predicate{Name: fmt.Sprintf("text %q", needle), Check: func(s Snapshot) (bool, string) {
		n := len(s.Find(needle))
		return n > 0, fmt.Sprintf("%d occurrences", n)
	}}
}

// NoText holds when needle appears in no row.
func NoText(needle string) Predicate {
	return Predicate{Name: fmt.Sprintf("no text %q", needle), Check: func(s Snapshot) (bool, string) {
		n := len(s.Find(needle))
		return n == 0, fmt.Sprintf("%d occurrences", n)
	}}
}

// Where is a predicate from a plain condition.
func Where(name string, check func(Snapshot) bool) Predicate {
	return Predicate{Name: name, Check: func(s Snapshot) (bool, string) {
		ok := check(s)
		return ok, fmt.Sprint(ok)
	}}
}

// Mark is the point an action is sent at: the frame current at that moment.
type Mark struct {
	Generation uint64
	frame      Snapshot
}

// Mark returns the current point, for a wait on what follows an event the
// terminal does not send itself.
func (t *Terminal) Mark() Mark {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.markLocked()
}

func (t *Terminal) markLocked() Mark {
	return Mark{Generation: t.frame.Generation, frame: t.frame}
}

// WaitOption narrows which frames satisfy a wait.
type WaitOption func(*waiter)

// After accepts only frames committed after the mark.
func After(m Mark) WaitOption {
	return func(w *waiter) { w.after = &m }
}

// Transition requires the predicate to be false at the mark or in a later
// frame before it holds, so that what was already on screen does not pass.
func Transition(m Mark) WaitOption {
	return func(w *waiter) { w.after, w.transition = &m, true }
}

type waiter struct {
	pred       Predicate
	after      *Mark
	transition bool
	armed      bool
	observed   string
	matched    Snapshot
	done       chan error
}

func (w *waiter) observe(s Snapshot) bool {
	ok, observed := w.pred.Check(s)
	w.observed = observed
	if w.transition && !ok {
		w.armed = true
	}
	if !ok || (w.after != nil && s.Generation <= w.after.Generation) || (w.transition && !w.armed) {
		return false
	}
	w.matched = s
	return true
}

// WaitError reports a wait that did not end in its predicate holding.
type WaitError struct {
	Predicate string
	Observed  string
	Cause     error
	// Frames are the last committed frames, oldest first, redacted.
	Frames []Snapshot
}

func (e *WaitError) Error() string {
	var b strings.Builder
	fmt.Fprintf(&b, "waiting for %s: %v (last observed: %s)", e.Predicate, e.Cause, e.Observed)
	if n := len(e.Frames); n > 0 {
		last := e.Frames[n-1]
		fmt.Fprintf(&b, "\nlast frame, generation %d, %dx%d:\n%s", last.Generation, last.Cols, last.Rows, last.Text())
	}
	return b.String()
}

func (e *WaitError) Unwrap() error { return e.Cause }

// WaitFor returns the first frame that satisfies pred. The current frame and
// each committed frame are evaluated under the lock that commits them, so no
// frame is skipped. ctx carries the deadline.
func (t *Terminal) WaitFor(ctx context.Context, pred Predicate, opts ...WaitOption) (Snapshot, error) {
	w := &waiter{pred: pred, done: make(chan error, 1)}
	for _, opt := range opts {
		opt(w)
	}
	t.mu.Lock()
	satisfied := false
	if w.transition {
		ok, observed := pred.Check(w.after.frame)
		w.armed, w.observed = !ok, observed
		for _, s := range t.history {
			if s.Generation > w.after.Generation && w.observe(s) {
				satisfied = true
				break
			}
		}
	} else {
		satisfied = w.observe(t.frame)
	}
	switch {
	case satisfied:
		t.mu.Unlock()
		return w.matched, nil
	case t.ended:
		defer t.mu.Unlock()
		return Snapshot{}, t.fail(w, ErrExited)
	}
	t.waiters[w] = struct{}{}
	t.mu.Unlock()

	select {
	case err := <-w.done:
		if err == nil {
			return w.matched, nil
		}
		t.mu.Lock()
		defer t.mu.Unlock()
		return Snapshot{}, t.fail(w, err)
	case <-ctx.Done():
		t.mu.Lock()
		defer t.mu.Unlock()
		if _, waiting := t.waiters[w]; !waiting {
			if err := <-w.done; err == nil {
				return w.matched, nil
			}
		}
		delete(t.waiters, w)
		return Snapshot{}, t.fail(w, ctx.Err())
	}
}

// fail builds the report of a wait. t.mu is held.
func (t *Terminal) fail(w *waiter, cause error) error {
	if errors.Is(cause, ErrExited) && t.exitErr != nil {
		cause = fmt.Errorf("%w: %v", ErrExited, t.exitErr)
	}
	name := w.pred.Name
	if w.transition {
		name += " to appear anew"
	}
	err := &WaitError{Predicate: Redact(name), Observed: Redact(w.observed), Cause: cause}
	for _, s := range t.history[max(len(t.history)-6, 0):] {
		err.Frames = append(err.Frames, s.Redacted())
	}
	return err
}
