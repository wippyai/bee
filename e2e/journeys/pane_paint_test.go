package journeys

import (
	"fmt"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// ruler is one line longer than any pane, whose rows join into the line only
// when the terminal that wraps it is as wide as the pane. Its numbering makes
// every stretch of it unique.
var ruler = numbered(64)

func numbered(count int) string {
	var b strings.Builder
	for i := range count {
		fmt.Fprintf(&b, "%03d;", i)
	}
	return b.String()
}

func focusedPrinted(s term.Snapshot) string {
	for _, w := range ui.Windows(s) {
		if w.Focused {
			return w.Printed(s)
		}
	}
	return ""
}

// wrapped checks that every copy of the ruler the focused pane shows is whole.
func wrapped(s term.Snapshot) error {
	printed := focusedPrinted(s)
	if !strings.Contains(printed, ruler[:12]) {
		return nil
	}
	if started, whole := strings.Count(printed, ruler[:30]), strings.Count(printed, ruler); whole == 0 || whole != started {
		return fmt.Errorf("the agent's terminal is wrapped for another size than its pane: %d of %d lines are whole", whole, started)
	}
	return nil
}

// reopenPaint opens the only session from the Agents list and checks every
// frame from the key that opens it until its pane shows the ruler.
func (j *journey) reopenPaint(t *testing.T, d *bee.Display, action string) {
	t.Helper()
	j.openApp(t, d, "Agents", "1 session")
	mark, err := d.Key("enter")
	var loaded term.Snapshot
	if err == nil {
		loaded, err = d.WaitFor(deadline(t), term.Where("the pane showing the whole ruler", func(s term.Snapshot) bool {
			return strings.Contains(focusedPrinted(s), ruler)
		}), term.Transition(mark))
	}
	history := d.History()
	j.check(t, d, action, loaded, err)
	if len(history) > 0 && history[0].Generation > mark.Generation+1 {
		t.Fatalf("the frames of %s exceed the history", action)
	}
	for _, frame := range history {
		if frame.Generation <= mark.Generation || frame.Generation > loaded.Generation {
			continue
		}
		if fault := wrapped(frame); fault != nil {
			j.expect(t, "paint of "+action, frame, fault)
			return
		}
	}
}

// Every frame of an agent's pane reopened at another size is laid out for it.
func TestAgentReattachPaint(t *testing.T) {
	j := start(t, "agent-reattach")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	driver := drivers[1]
	d := j.display(t, bootSize)
	title := driver.provider + " · " + driver.profile
	j.do(t, d, "open Agents", choose(t, d, "Agents"), ui.WindowShows("Agents", "SESSIONS", "No sessions yet"))
	j.do(t, d, "N lists the profiles", key(d, "n"), ui.WindowShows("Agents", "PROFILES", "›"+drivers[0].profile))
	j.do(t, d, "down to "+driver.profile, key(d, "down"), ui.WindowShows("Agents", "›"+driver.profile))
	j.do(t, d, "choose "+driver.profile, key(d, "enter"), ui.WindowShows("Agents", "START AGENT", title))
	j.do(t, d, "start "+driver.provider, key(d, "enter"), ui.WindowShows(title, stub.Ready(driver.provider)))
	j.do(t, d, "the agent prints a long line", func() (term.Mark, error) { return d.Type(ruler + "\r") },
		term.Where("the line and its reply", func(s term.Snapshot) bool { return strings.Count(focusedPrinted(s), ruler) == 2 }))
	j.closeWindow(t, d)

	j.resize(t, d, atlasSizes[0])
	j.reopenPaint(t, d, "reopen at "+atlasSizes[0].String())
	j.closeWindow(t, d)

	j.resize(t, d, bootSize)
	j.reopenPaint(t, d, "reopen at "+bootSize.String())
	j.quit(t, d)
}

// An agent a message starts has no window. Every frame of the window opened
// later is laid out for its pane.
func TestAgentMessageStartPaint(t *testing.T) {
	j := start(t, "agent-message-paint")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "coordinator")
	j.grant(t, d, client, "sessions", "Manage agent sessions", "bee.mcp:sessions")

	opened := j.call(t, d, client, "session_open", map[string]any{
		"spec": map[string]any{"definition": agyDefinition}, "operation_key": "open"})
	sent := j.call(t, d, client, "session_send", map[string]any{
		"session": opened["session"], "input": ruler, "operation_key": "ruler"})
	j.call(t, d, client, "session_await", map[string]any{"subject": sent["work"], "timeout_ms": 45000})

	j.reopenPaint(t, d, "open the window of a message-started agent")
	j.quit(t, d)
}
