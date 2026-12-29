package ui

import (
	"fmt"
	"strings"
	"unicode/utf8"

	"github.com/wippyai/bee/e2e/term"
)

// App is a stock application of the Start menu and what its window shows once
// it has loaded.
type App struct {
	Name  string
	Ready []string
	// Footer says the app draws the shared footer, whose hints end with
	// "? help" at the right of the window's last row.
	Footer bool
}

// ShellPrompt is the prompt the harness gives the shell of a run.
const ShellPrompt = "e2e$"

// StockApps are the applications a fresh desktop offers, in menu order.
var StockApps = []App{
	{Name: "Agents", Ready: []string{"SESSIONS", "No sessions yet"}, Footer: true},
	{Name: "Needs you", Ready: []string{"NEEDS YOU", "No decisions needed"}, Footer: true},
	{Name: "Library", Ready: []string{"LIBRARY", "Nothing installed yet"}, Footer: true},
	{Name: "Terminal", Ready: []string{ShellPrompt}},
	{Name: "Settings", Ready: []string{"BEE SETTINGS", "Theme "}, Footer: true},
	{Name: "Processes", Ready: []string{"PROCESSES", "goroutines"}, Footer: true},
}

// StartEntries are the labels of the Start menu of a fresh desktop.
var StartEntries = []string{"Agents", "Needs you", "Library", "Terminal", "Settings", "Processes", "Recent failures", "Bees", "Exit"}

// footerMargin is the columns the shared footer leaves free at its right.
const footerMargin = 2

// Loaded holds when the app's window shows its content laid out for the
// window's size. An app paints at the compact size before it learns the size
// of its window, and that first paint does not count.
func Loaded(app App) term.Predicate {
	shows := WindowShows(app.Name, app.Ready...)
	name := fmt.Sprintf("window %q loaded and filling its frame", app.Name)
	return term.Predicate{Name: name, Check: func(s term.Snapshot) (bool, string) {
		ok, observed := shows.Check(s)
		if !ok || !app.Footer {
			return ok, observed
		}
		w, _ := Find(s, app.Name)
		lines := strings.Split(w.Body(s), "\n")
		last := lines[len(lines)-1]
		if !strings.HasSuffix(last, "? help") || utf8.RuneCountInString(last) < w.Rect.W-2-footerMargin {
			return false, fmt.Sprintf("the last row of the window is %q", last)
		}
		return true, "loaded"
	}}
}
