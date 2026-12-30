package journeys

import (
	"fmt"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// reading checks that no frame between opening a window and showing its data
// states that there is nothing: each claim is false for the data the run holds.
func (j *journey) reading(t *testing.T, d *bee.Display, action string, send func() (term.Mark, error), loaded term.Predicate, claims ...string) {
	t.Helper()
	mark, err := send()
	var frame term.Snapshot
	if err == nil {
		frame, err = d.WaitFor(deadline(t), loaded, term.Transition(mark))
	}
	history := d.History()
	j.check(t, d, action, frame, err)
	if len(history) > 0 && history[0].Generation > mark.Generation+1 {
		t.Fatalf("the frames of %s exceed the history", action)
	}
	for _, shown := range history {
		if shown.Generation <= mark.Generation || shown.Generation > frame.Generation {
			continue
		}
		for _, claim := range claims {
			if shown.Contains(claim) {
				j.expect(t, action+" claims nothing unread", shown, fmt.Errorf("%s shows %q before its data", action, claim))
				return
			}
		}
	}
}

// A window states that it has nothing only after its read answers so: with a
// session, a waiting request, a paired client and Bee installed, no frame of
// opening an app claims otherwise.
func TestNothingClaimedUnread(t *testing.T) {
	j := start(t, "unread")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "paired-client")
	j.grant(t, d, client, "authoring", "Build workspace applications", "bee.mcp:authoring")
	j.startAgy(t, d)
	j.closeWindow(t, d)
	if _, err := j.run.Pair(deadline(t), "waiting-client"); err != nil {
		t.Fatal(err)
	}
	j.see(t, d, "a request waits", term.HasText("1 Needs you"))

	j.reading(t, d, "open Agents", choose(t, d, "Agents"), ui.WindowShows("Agents", "1 session", agyTitle),
		"No sessions yet", "0 sessions")
	j.reading(t, d, "list the profiles", key(d, "n"), ui.WindowShows("Agents", "›Antigravity CLI"),
		"No profiles are ready", "0 profiles")
	j.do(t, d, "back to the sessions", key(d, "esc"), ui.WindowShows("Agents", "SESSIONS", "1 session"))
	j.reading(t, d, "list the MCP clients", key(d, "m"), ui.WindowShows("MCP clients", "paired-client"),
		"No external clients", "0 clients")
	j.closeWindow(t, d)
	j.closeWindow(t, d)

	j.reading(t, d, "open Needs you", choose(t, d, "Needs you"), ui.WindowShows("Needs you", "1 pending"),
		"No decisions needed", "0 pending")
	j.reading(t, d, "list the saved permissions", key(d, "u"), ui.WindowShows("Needs you", "YOUR ACCESS", "Agent access"),
		"No saved permissions", "0 permissions")
	j.closeWindow(t, d)

	j.reading(t, d, "open Library", choose(t, d, "Library"), ui.WindowShows("Library", "1 installed", "◫ Bee"),
		"Nothing installed yet", "0 installed")
	j.closeWindow(t, d)

	j.reading(t, d, "open Processes", choose(t, d, "Processes"), ui.WindowShows("Processes", "PROCESSES", "goroutines"),
		"No processes", "0 processes")
	j.closeWindow(t, d)
	j.reading(t, d, "open Settings", choose(t, d, "Settings"), ui.WindowShows("Settings", "BEE SETTINGS", "Theme "),
		"No themes")
	j.closeWindow(t, d)
	j.quit(t, d)
}
