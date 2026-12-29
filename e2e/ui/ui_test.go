package ui

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/term"
)

// recorded replays a frame recorded from Bee at 100x30.
func recorded(t *testing.T, name string) term.Snapshot {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("testdata", name+".ansi"))
	if err != nil {
		t.Fatal(err)
	}
	rows := strings.TrimSuffix(string(raw), "\n")
	return term.Replay(term.Size{Cols: 100, Rows: 30}, []byte(strings.ReplaceAll(rows, "\n", "\r\n")))
}

func TestStartMenu(t *testing.T) {
	s := recorded(t, "start-menu")
	bar := TopBar(s)
	if !bar.Present || !bar.MenuOpen || bar.Desktop != "Desktop 1 · project" || len(bar.Tabs) != 0 {
		t.Errorf("bar %+v", bar)
	}
	entries, ok := StartMenu(s)
	if !ok || !slices.Equal(Labels(entries), StartEntries) {
		t.Fatalf("entries %v %q", ok, Labels(entries))
	}
	if !entries[0].Selected || entries[1].Selected || entries[len(entries)-1].Shortcut != "Ctrl+Q" {
		t.Errorf("entries %+v", entries)
	}
	if len(Windows(s)) != 0 || len(Dialogs(s)) != 0 {
		t.Errorf("windows %v dialogs %v", Windows(s), Dialogs(s))
	}
}

func TestWindows(t *testing.T) {
	s := recorded(t, "library")
	windows := Windows(s)
	if len(windows) != 1 || windows[0].Title != "Library" || !windows[0].Focused {
		t.Fatalf("windows %+v", windows)
	}
	if faults := Faults(s, windows[0]); len(faults) != 0 {
		t.Errorf("faults %v", faults)
	}
	if ok, observed := Loaded(StockApps[2]).Check(s); !ok {
		t.Errorf("loaded: %s", observed)
	}
	if ok, _ := Loaded(StockApps[0]).Check(s); ok {
		t.Error("an absent window is loaded")
	}

	s = recorded(t, "two-windows")
	var titles []string
	focused := ""
	for _, w := range Windows(s) {
		titles = append(titles, w.Title)
		if w.Focused {
			focused = w.Title
		}
	}
	if !slices.Contains(titles, "Agents") || focused != "Agents" {
		t.Errorf("windows %v, focused %q", titles, focused)
	}
	var tabs []string
	for _, tab := range TopBar(s).Tabs {
		tabs = append(tabs, tab.Title)
	}
	if !slices.Equal(tabs, []string{"Library", "Agents"}) {
		t.Errorf("tabs %q", tabs)
	}
}

func TestFaultsReportBrokenFrames(t *testing.T) {
	s := recorded(t, "library")
	w := Windows(s)[0]
	s.Cells[w.Rect.Y+3][w.Rect.X].G = "x"
	s.Cells[w.Rect.Y+w.Rect.H-1][w.Rect.X+5].G = " "
	faults := strings.Join(Faults(s, w), "; ")
	for _, want := range []string{"left border", "bottom"} {
		if !strings.Contains(faults, want) {
			t.Errorf("faults %q lack %q", faults, want)
		}
	}
}

func TestDialogAndFailures(t *testing.T) {
	dialogs := Dialogs(recorded(t, "dialog"))
	if len(dialogs) != 1 || dialogs[0].Title != "Add workspace" || !slices.Equal(dialogs[0].Buttons, []string{"Add", "Cancel"}) {
		t.Errorf("dialogs %+v", dialogs)
	}
	s := recorded(t, "failures")
	failures, ok := RecentFailures(s)
	if !ok || failures.Count != 0 || len(failures.Lines) == 0 || failures.Lines[0] != "Nothing has failed on this node" {
		t.Errorf("failures %v %+v", ok, failures)
	}
	if _, ok := RecentFailures(recorded(t, "start-menu")); ok {
		t.Error("the panel is read where there is none")
	}
}
