package journeys

import (
	"errors"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// open starts a display of a folder of the run and waits for its desktop.
func (j *journey) open(t *testing.T, folder string, size term.Size) *bee.Display {
	t.Helper()
	d, err := j.run.DisplayIn(folder, size)
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, d, "start bee "+size.String(), ui.Desktop())
	return d
}

// Two folders of one hive are two nodes: a second display of a folder takes a
// desktop of its own, each sees the other bee, and Processes counts both.
func TestHive(t *testing.T) {
	j := start(t, "hive")
	j.hive(t)
	beta, err := j.run.Folder("beta")
	if err != nil {
		t.Fatal(err)
	}
	size := term.Size{Cols: 150, Rows: 42}

	j.run.Record.Phase("displays")
	first := j.open(t, j.run.Project, size)
	second := j.open(t, j.run.Project, size)
	j.see(t, second, "the second display takes its own desktop", term.HasText("Desktop 2 · project"))
	other := j.open(t, beta, size)
	j.see(t, other, "the other folder is a bee of its own", term.HasText("Desktop 1 · beta"))

	j.run.Record.Phase("bees")
	j.do(t, first, "F3 shows this bee and the other", key(first, "f3"), term.Where("both bees and both displays", func(s term.Snapshot) bool {
		return s.Contains("Desktop 2") && s.Contains("other display") && s.Contains("beta")
	}))
	j.do(t, first, "the other bee's tab browses it", func() (term.Mark, error) {
		at := first.Screen().Find("e2e · beta")
		if len(at) == 0 {
			return term.Mark{}, errors.New("the panel has no tab of the other bee")
		}
		return first.Click(at[0], term.Left)
	}, term.Where("the other bee's desktops", func(s term.Snapshot) bool { return s.Contains("Desktop 1 · 0 apps · beta") }))
	j.do(t, first, "esc closes the panel", key(first, "esc"), term.Where("the panel is closed", func(s term.Snapshot) bool { return !s.Contains("DESKTOPS") }))

	j.run.Record.Phase("folders")
	gamma, err := j.run.Folder("gamma")
	if err != nil {
		t.Fatal(err)
	}
	panel := term.Where("the folders of this bee", func(s term.Snapshot) bool { return s.Contains("Add folder…") })
	j.do(t, second, "F3 lists the folders", key(second, "f3"), panel)
	j.do(t, second, "A asks for a folder", key(second, "a"), term.HasText("Add workspace"))
	if _, err := second.Type(gamma); err != nil {
		t.Fatal(err)
	}
	j.do(t, second, "the desktop works in the new folder", key(second, "enter"), term.Where("the bar names gamma", func(s term.Snapshot) bool {
		return strings.HasSuffix(ui.TopBar(s).Desktop, "gamma") && s.Contains("✓ gamma")
	}))

	j.run.Record.Phase("processes")
	j.openApp(t, first, "Processes", "PROCESSES")
	j.do(t, first, "Tab reaches the Hive view", click(first, "Processes", "Hive"), ui.WindowShows("Processes", "2 of 2 nodes"))
}
