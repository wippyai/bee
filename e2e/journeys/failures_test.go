package journeys

import (
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// failuresOpen holds when the Recent failures window has the node's answer.
func failuresOpen() term.Predicate {
	return term.Where("the Recent failures window", func(s term.Snapshot) bool {
		_, open := ui.RecentFailures(s)
		return open
	})
}

func failuresGone() term.Predicate {
	return term.Where("no Recent failures window", func(s term.Snapshot) bool {
		_, open := ui.Find(s, ui.FailuresTitle)
		return !open
	})
}

// onDesktopMenu right-clicks the background and waits for the menu.
func (j *journey) onDesktopMenu(t *testing.T, d *bee.Display) term.Snapshot {
	t.Helper()
	at, free := ui.Background(d.Screen())
	if !free {
		t.Fatal("a window covers the whole desktop")
	}
	return j.do(t, d, "right-click the background", func() (term.Mark, error) { return d.Click(at, term.Right) },
		term.HasText("Restore windows"))
}

// openFailures opens the window from the desktop menu.
func (j *journey) openFailures(t *testing.T, d *bee.Display) term.Snapshot {
	t.Helper()
	menu := j.onDesktopMenu(t, d)
	at, offered := ui.ContextMenuEntry(menu, ui.FailuresTitle)
	if !offered {
		t.Fatal("the desktop menu does not offer Recent failures")
	}
	return j.do(t, d, "Recent failures opens", func() (term.Mark, error) { return d.Click(at, term.Left) }, failuresOpen())
}

// asWindow reports whether the frame shows the window titled title framed, with
// its controls, as the one focused window whose tab alone is highlighted.
func asWindow(s term.Snapshot, title string) error {
	w, ok := ui.Find(s, title)
	if !ok {
		return fmt.Errorf("no window %q", title)
	}
	top := s.Row(w.Rect.Y)
	for _, control := range []string{"−", "□", "×"} {
		if !strings.Contains(top, control) {
			return fmt.Errorf("the frame of %q lacks %s", title, control)
		}
	}
	var focused []string
	for _, tab := range ui.TopBar(s).Tabs {
		if tab.Focused {
			focused = append(focused, tab.Title)
		}
	}
	if !slices.Equal(focused, []string{title}) {
		return fmt.Errorf("the highlighted tabs are %q, want %q alone", focused, title)
	}
	if !w.Focused {
		return fmt.Errorf("window %q is not focused", title)
	}
	return nil
}

func focusedTab(title string) term.Predicate {
	return term.Predicate{Name: "the focus on " + title, Check: func(s term.Snapshot) (bool, string) {
		if err := asWindow(s, title); err != nil {
			return false, err.Error()
		}
		return true, "focused"
	}}
}

// snap moves the window titled title through the menu of its tab.
func (j *journey) snap(t *testing.T, d *bee.Display, title, entry string) {
	t.Helper()
	tabs := ui.TopBar(d.Screen()).Tabs
	i := slices.IndexFunc(tabs, func(tab ui.Tab) bool { return tab.Title == title })
	if i < 0 {
		t.Fatalf("no tab %q", title)
	}
	menu := j.do(t, d, "the menu of "+title, func() (term.Mark, error) { return d.Click(tabs[i].At, term.Right) }, term.HasText(entry))
	at, offered := ui.ContextMenuEntry(menu, entry)
	if !offered {
		t.Fatalf("the window menu does not offer %q", entry)
	}
	j.do(t, d, entry, func() (term.Mark, error) { return d.Click(at, term.Left) },
		term.Where(title+" at its half", func(s term.Snapshot) bool {
			w, ok := ui.Find(s, title)
			return ok && (entry == "Snap left" && w.Rect.X == 0 || entry == "Snap right" && w.Rect.X+w.Rect.W == s.Cols)
		}))
}

// A kept failure opens as a window from the top-bar notice, the desktop menu
// and Processes, and stands beside a Terminal window like any other.
func TestRecentFailuresWindow(t *testing.T) {
	j := start(t, "failures-window")
	d, err := j.run.Display(bootSize, "agent", "bee.driver.none.profiles:default_window")
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, d, "the start fails", term.HasText("Agent launch failed"))
	j.do(t, d, "Esc closes the window", key(d, "esc"), ui.NoWindows())
	noticed := j.see(t, d, "the bar reports the failure", term.HasText("! Failure"))

	j.run.Record.Phase("notice")
	at := noticed.Find("! Failure")[0]
	opened := j.do(t, d, "the notice opens the window", func() (term.Mark, error) { return d.Click(at, term.Left) }, failuresOpen())
	j.expect(t, "it is a window with its tab", opened, asWindow(opened, ui.FailuresTitle))
	var held error
	if listed, _ := ui.RecentFailures(opened); listed.Count == 0 || ui.TopBar(opened).Failure {
		held = fmt.Errorf("%d kept, notice %t", listed.Count, ui.TopBar(opened).Failure)
	}
	j.expect(t, "the failure is listed and the notice is gone", opened, held)

	j.run.Record.Phase("beside a terminal")
	j.do(t, d, "open Terminal", choose(t, d, "Terminal"), ui.WindowShows("Terminal", ui.ShellPrompt))
	j.snap(t, d, ui.FailuresTitle, "Snap left")
	j.snap(t, d, "Terminal", "Snap right")
	both := j.see(t, d, "Terminal holds the focus", focusedTab("Terminal"))
	var beside error
	if _, ok := ui.Find(both, ui.FailuresTitle); !ok {
		beside = errors.New("the failures window is gone")
	}
	j.expect(t, "the failures window stands beside it", both, beside)
	j.do(t, d, "Terminal takes a command", func() (term.Mark, error) { return d.Type("echo beside-$((6*7))\r") },
		ui.WindowShows("Terminal", "beside-42"))
	j.do(t, d, "Alt+Tab reaches the failures window", key(d, "alt+tab"), focusedTab(ui.FailuresTitle))
	j.do(t, d, "Alt+Tab returns to Terminal", key(d, "alt+tab"), focusedTab("Terminal"))
	back := j.do(t, d, "Alt+Tab again", key(d, "alt+tab"), focusedTab(ui.FailuresTitle))

	j.run.Record.Phase("close box")
	w, _ := ui.Find(back, ui.FailuresTitle)
	var box term.Point
	for _, cell := range back.Find("×") {
		if cell.Y == w.Rect.Y && w.Rect.Contains(cell) {
			box = cell
		}
	}
	j.do(t, d, "the close box closes it", func() (term.Mark, error) { return d.Click(box, term.Left) }, failuresGone())
	j.see(t, d, "Terminal keeps working", focusedTab("Terminal"))

	j.run.Record.Phase("desktop menu")
	j.openFailures(t, d)
	j.do(t, d, "Ctrl+W closes it", key(d, "ctrl+w"), failuresGone())
	j.closeWindow(t, d)
	j.offersInStart(t, d, ui.StartEntries)
	j.do(t, d, "close Start", key(d, "esc"), ui.StartClosed())

	j.run.Record.Phase("processes")
	processes := j.openApp(t, d, "Processes", "PROCESSES", "Recent failures (")
	window, _ := ui.Find(processes, "Processes")
	_, count, _ := strings.Cut(window.Body(processes), "Recent failures (")
	count, _, _ = strings.Cut(count, ")")
	var counted error
	if n, err := strconv.Atoi(count); err != nil || n < 1 {
		counted = fmt.Errorf("Processes counts %q", count)
	}
	j.expect(t, "Processes shows the count", processes, counted)
	var leaked error
	if listed, _ := ui.RecentFailures(opened); len(listed.Lines) > 0 {
		for _, line := range listed.Lines {
			if utf8.RuneCountInString(line) > 20 && strings.Contains(window.Body(processes), line) {
				leaked = fmt.Errorf("Processes shows %q", line)
			}
		}
	}
	j.expect(t, "Processes shows none of the failure's text", processes, leaked)
	asked := j.do(t, d, "F opens the window", key(d, "f"), failuresOpen())
	j.expect(t, "it is a window with its tab", asked, asWindow(asked, ui.FailuresTitle))
	j.do(t, d, "Esc closes it", key(d, "esc"), failuresGone())
	j.quit(t, d)
}
