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

func TestBarReadsBadgeFailureAndHiddenTabs(t *testing.T) {
	bar := " BEE ▾  ‹2  Agents   3›        ! Failure  ! 2 Needs you  Desktop 1 · project ▾ "
	s := term.Replay(term.Size{Cols: len([]rune(bar)), Rows: 2}, []byte(bar))
	read := TopBar(s)
	if read.Alert != "! 2 Needs you" || !read.Failure || !read.HiddenTabs || read.Desktop != "Desktop 1 · project" {
		t.Errorf("bar %+v", read)
	}
	for _, tab := range read.Tabs {
		if strings.Contains(tab.Title, "Needs") || strings.Contains(tab.Title, "Failure") {
			t.Errorf("the badge is read as a tab: %+v", read.Tabs)
		}
	}
}

func TestWindowReaders(t *testing.T) {
	rows := []string{
		"╭─ Needs you ───────────── −  □  × ╮",
		"│›◷ Allow Docker network…          │",
		"│ step 1 › step 2                  │",
		"│  Approve  F10 More       ? help  │",
		"╰──────────────────────────────────╯",
	}
	s := term.Replay(term.Size{Cols: 40, Rows: 8}, []byte("\r\n"+strings.Join(rows, "\r\n")))
	w, ok := Find(s, "Needs you")
	if !ok {
		t.Fatal("no window")
	}
	if got := w.SelectedRows(s); !slices.Equal(got, []string{"◷ Allow Docker network…"}) {
		t.Errorf("selected %q", got)
	}
	if len(w.Truncated(s)) != 1 || !w.HelpHint(s) || !w.Overflow(s) {
		t.Errorf("truncated %q help %t overflow %t", w.Truncated(s), w.HelpHint(s), w.Overflow(s))
	}
	if !strings.Contains(strings.Join(Faults(s, w), ";"), "cramped") {
		t.Errorf("faults %q", Faults(s, w))
	}
	if SizeClass(160, 48) != Wide || SizeClass(120, 36) != Standard || SizeClass(80, 24) != Compact || SizeClass(160, 23) != Narrow {
		t.Error("size classes")
	}
}

func TestNarrowEmptyBarHasNoTabs(t *testing.T) {
	bar := " BEE ▾  F1 Start                      Desktop 1 · project ▾"
	if read := TopBar(term.Replay(term.Size{Cols: 60, Rows: 18}, []byte(bar))); len(read.Tabs) != 0 {
		t.Errorf("tabs %+v", read.Tabs)
	}
}

func TestProseOfAMaximizedWindow(t *testing.T) {
	bar := " BEE ▾   ▣ agy · Antigravity CLI…                                  Desktop 1 · project ▾"
	s := term.Replay(term.Size{Cols: 90, Rows: 6}, []byte("\x1b[7m"+bar[:len(" BEE ▾ ")]+"\x1b[0m"+bar[len(" BEE ▾ "):]+"\r\n>  waiting\r\n? for shortcuts"))
	prose, ok := Prose(s, "agy · Antigravity CLI · local")
	if !ok || prose != "> waiting ? for shortcuts" {
		t.Errorf("maximized window: %t %q, tabs %+v", ok, prose, TopBar(s).Tabs)
	}
	if _, ok := Prose(s, "Agents"); ok {
		t.Error("another title reads the maximized window")
	}
}
