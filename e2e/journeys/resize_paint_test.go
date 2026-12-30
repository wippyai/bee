package journeys

import (
	"errors"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// paneRows are the rows of the content of the window titled title, padded to
// the content width: inside its frame, or everything under the bar while the
// window holds the full pane.
func paneRows(s term.Snapshot, title string) []string {
	area := term.Rect{X: 0, Y: 1, W: s.Cols, H: s.Rows - 1}
	if w, ok := ui.Find(s, title); ok {
		area = term.Rect{X: w.Rect.X + 1, Y: w.Rect.Y + 1, W: w.Rect.W - 2, H: w.Rect.H - 2}
	}
	var rows []string
	for y := area.Y; y < area.Y+area.H; y++ {
		var b strings.Builder
		for x := area.X; x < area.X+area.W; x++ {
			b.WriteString(s.Cells[y][x].Glyph())
		}
		rows = append(rows, b.String())
	}
	return rows
}

// resizePaint toggles the full pane of the open window and checks that every
// frame until the content fits the new size shows content.
func (j *journey) resizePaint(t *testing.T, d *bee.Display, title, action string, framed bool, fits func([]string) bool) {
	t.Helper()
	mark, err := d.Key("f11")
	var loaded term.Snapshot
	if err == nil {
		loaded, err = d.WaitFor(deadline(t), term.Where("content of the new size", func(s term.Snapshot) bool {
			_, inFrame := ui.Find(s, title)
			return inFrame == framed && fits(paneRows(s, title))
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
		if strings.TrimSpace(strings.Join(paneRows(frame, title), "")) == "" {
			j.expect(t, "blank during "+action, frame, errors.New("the pane is empty while its window changes size"))
			return
		}
	}
}

// footed holds when the shared footer ends the content at its right edge.
func footed(rows []string) bool {
	if len(rows) == 0 {
		return false
	}
	last := strings.TrimRight(rows[len(rows)-1], " ")
	return strings.HasSuffix(last, "? help") && utf8.RuneCountInString(last) >= utf8.RuneCountInString(rows[len(rows)-1])-2
}

// An open app window keeps showing its content while it grows and shrinks.
func TestAppResizePaint(t *testing.T) {
	j := start(t, "app-resize-paint")
	d := j.display(t, bootSize)
	j.do(t, d, "open Needs you", choose(t, d, needsYou.Name), ui.Loaded(needsYou))
	j.resizePaint(t, d, needsYou.Name, "grow Needs you to the full pane", false, footed)
	j.resizePaint(t, d, needsYou.Name, "shrink Needs you to its window", true, footed)
	j.quit(t, d)
}

// An agent window keeps showing its terminal while it grows and shrinks.
func TestAgentResizePaint(t *testing.T) {
	j := start(t, "agent-resize-paint")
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
	// The line and its reply are whole once the terminal wraps at the pane's width.
	whole := func(rows []string) bool { return strings.Count(strings.Join(rows, ""), ruler) == 2 }
	j.resizePaint(t, d, title, "grow the agent to the full pane", false, whole)
	j.resizePaint(t, d, title, "shrink the agent to its window", true, whole)
	j.quit(t, d)
}
