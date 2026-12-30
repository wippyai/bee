// Package journeys holds the end-to-end tests of the Bee binary BEE names,
// driven through its screen.
package journeys

import (
	"context"
	"fmt"
	"os"
	"testing"
	"time"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// isolation are the changes a tier makes to the harness namespace.
var isolation []bee.Option

func TestMain(m *testing.M) {
	stub.Dispatch()
	if binary := os.Getenv("BEE"); binary != "" {
		if err := bee.Isolate(binary, isolation...); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	}
	os.Exit(m.Run())
}

// stepBound is the deadline of one step, capped by the test's own.
const stepBound = 60 * time.Second

type journey struct {
	run *bee.Run
}

// start creates the run of a journey and closes it with the test, which fails
// when a process of the run stays behind.
func start(t *testing.T, name string) *journey {
	t.Helper()
	if os.Getenv("BEE") == "" {
		t.Skip("BEE names no binary to test")
	}
	binary, err := bee.Binary()
	if err != nil {
		t.Fatal(err)
	}
	run, err := bee.NewRun("", name, binary)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("run directory: %s", bee.HostPath(run.Dir))
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), stepBound)
		defer cancel()
		if err := run.Close(ctx); err != nil {
			t.Error(err)
		}
		t.Logf("contact sheets: %s", bee.HostPath(run.Artifacts))
	})
	return &journey{run: run}
}

func deadline(t *testing.T) context.Context {
	limit := time.Now().Add(stepBound)
	if end, ok := t.Deadline(); ok && end.Add(-10*time.Second).Before(limit) {
		limit = end.Add(-10 * time.Second)
	}
	ctx, cancel := context.WithDeadline(context.Background(), limit)
	t.Cleanup(cancel)
	return ctx
}

// check records the frame a step led to. A failed step writes the frames
// before it and ends the test.
func (j *journey) check(t *testing.T, d *bee.Display, action string, frame term.Snapshot, err error) term.Snapshot {
	t.Helper()
	if err != nil {
		frame = d.Screen()
	}
	entry, recordErr := j.run.Record.Frame(action, frame, err)
	if recordErr != nil {
		t.Fatalf("record %s: %v", action, recordErr)
	}
	if err != nil {
		if ringErr := j.run.Record.Ring(t.Name()+" "+action, d.History()); ringErr != nil {
			t.Log(ringErr)
		}
		t.Fatalf("step %q failed, last frame %s\n%v", action, bee.HostPath(entry.Files.PNG), err)
	}
	return frame
}

// see waits for a condition that needs no transition.
func (j *journey) see(t *testing.T, d *bee.Display, action string, want term.Predicate) term.Snapshot {
	t.Helper()
	frame, err := d.WaitFor(deadline(t), want)
	return j.check(t, d, action, frame, err)
}

// do sends input and waits for the condition to come to hold after it.
func (j *journey) do(t *testing.T, d *bee.Display, action string, send func() (term.Mark, error), want term.Predicate) term.Snapshot {
	t.Helper()
	mark, err := send()
	var frame term.Snapshot
	if err == nil {
		frame, err = d.WaitFor(deadline(t), want, term.Transition(mark))
	}
	return j.check(t, d, action, frame, err)
}

func key(d *bee.Display, specs ...string) func() (term.Mark, error) {
	return func() (term.Mark, error) { return d.Key(specs...) }
}

func choose(t *testing.T, d *bee.Display, path ...string) func() (term.Mark, error) {
	return func() (term.Mark, error) { return ui.Choose(deadline(t), d.Terminal, path...) }
}

// display starts bee and waits for its desktop.
func (j *journey) display(t *testing.T, size term.Size) *bee.Display {
	t.Helper()
	began := time.Now()
	d, err := j.run.Display(size)
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, d, "start bee "+size.String(), ui.Desktop())
	j.run.Record.Timing("start to desktop", time.Since(began))
	return d
}

func (j *journey) quit(t *testing.T, d *bee.Display) {
	t.Helper()
	began := time.Now()
	err := d.Quit(deadline(t))
	j.run.Record.Timing("ctrl+q to exit", time.Since(began))
	j.check(t, d, "quit with ctrl+q", d.Screen(), err)
}
