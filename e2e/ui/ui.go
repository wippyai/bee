// Package ui reads Bee's screen: the top bar, the Start menu, windows,
// dialogs and Recent failures. It is the one place of the harness that knows
// how the screen is laid out; it follows src/shell and src/ui of the product.
package ui

import (
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/wippyai/bee/e2e/term"
)

// Tab is a window's entry in the top bar.
type Tab struct {
	Title   string
	At      term.Point
	Focused bool
}

// Bar is the top bar.
type Bar struct {
	// Present reports that the row is Bee's bar: the BEE button at its left.
	Present  bool
	MenuOpen bool
	// Desktop is the workspace button at the right, "Desktop 1 · folder".
	Desktop string
	Tabs    []Tab
	// Alert is the attention badge: "! 2 Needs you", "! Install failed" or
	// "✓ Installed".
	Alert string
	// Failure reports the notice of a service failure nobody has looked at.
	Failure bool
	// HiddenTabs reports tabs the bar holds beyond its width.
	HiddenTabs bool
}

// beeWidth is the width of the " BEE ▾ " button.
const beeWidth = 7

// cells returns the text of the cells [from, to) of row y.
func cells(s term.Snapshot, y, from, to int) string {
	if y < 0 || y >= len(s.Cells) {
		return ""
	}
	var b strings.Builder
	for x := max(from, 0); x < min(to, len(s.Cells[y])); x++ {
		b.WriteString(s.Cells[y][x].Glyph())
	}
	return b.String()
}

func glyph(s term.Snapshot, x, y int) string {
	if y < 0 || y >= len(s.Cells) || x < 0 || x >= len(s.Cells[y]) {
		return ""
	}
	return s.Cells[y][x].Glyph()
}

// TopBar reads the first row.
func TopBar(s term.Snapshot) Bar {
	var bar Bar
	button := cells(s, 0, 0, beeWidth)
	switch button {
	case " BEE ▾ ":
		bar.Present = true
	case " BEE ▴ ":
		bar.Present, bar.MenuOpen = true, true
	default:
		return bar
	}
	end := s.Cols
	for x := beeWidth; x < s.Cols; x++ {
		if rest := cells(s, 0, x, s.Cols); strings.HasPrefix(rest, "Desktop ") {
			bar.Desktop = strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(rest), "▾"))
			end = x
			break
		}
	}
	if len(s.Cells) == 0 {
		return bar
	}
	// The badge and the failure notice stand before the desktop button, after
	// the tabs.
	strip := cells(s, 0, beeWidth, end)
	if m := badge.FindStringIndex(strip); m != nil {
		bar.Alert = strings.TrimSpace(strip[m[0]:m[1]])
		end = min(end, beeWidth+utf8.RuneCountInString(strip[:m[0]]))
	}
	if i := strings.Index(strip, " ! Failure "); i >= 0 {
		bar.Failure = true
		end = min(end, beeWidth+utf8.RuneCountInString(strip[:i]))
	}
	// A bar without tabs says so.
	switch strings.TrimSpace(cells(s, 0, beeWidth, end)) {
	case "No applications open · F1 Start", "F1 Start":
		return bar
	}
	bar.HiddenTabs = hidden.MatchString(cells(s, 0, beeWidth, end))
	plain := s.Cells[0][end-1].Bg
	for x := beeWidth; x < end; x++ {
		if glyph(s, x, 0) == " " {
			continue
		}
		// A title ends before two blank cells.
		stop := x
		for stop < end && !(glyph(s, stop, 0) == " " && glyph(s, stop+1, 0) == " ") {
			stop++
		}
		bar.Tabs = append(bar.Tabs, Tab{Title: strings.TrimSpace(cells(s, 0, x, stop)), At: term.Point{X: x, Y: 0},
			Focused: s.Cells[0][x].Bg != plain})
		x = stop
	}
	return bar
}

var (
	badge  = regexp.MustCompile(` (?:! \d+ Needs you|! Install failed|✓ Installed) `)
	hidden = regexp.MustCompile(`(?:^|\s)‹\d*(?:\s|$)|(?:^|\s)\d*›(?:\s|$)`)
)

// boxAt reports the rounded box whose top left corner is at (x, y): the column
// of its top right corner on the same row.
func boxAt(s term.Snapshot, x, y int) (right int, ok bool) {
	if glyph(s, x, y) != "╭" {
		return 0, false
	}
	for r := x + 1; r < s.Cols; r++ {
		switch glyph(s, r, y) {
		case "╮":
			return r, true
		case "╭":
			return 0, false
		}
	}
	return 0, false
}

// bottomOf is the row of the box's bottom left corner, or the last row when it
// has none.
func bottomOf(s term.Snapshot, x, y int) int {
	for b := y + 1; b < s.Rows; b++ {
		if glyph(s, x, b) == "╰" {
			return b
		}
	}
	return s.Rows - 1
}

// Window is a framed window of the desktop.
type Window struct {
	Title   string
	Rect    term.Rect
	Focused bool
}

// Windows returns the framed windows: boxes with a close control at the right
// of their top border. A full-pane window has no frame.
func Windows(s term.Snapshot) []Window {
	var found []Window
	tabs := TopBar(s).Tabs
	for y := 1; y < s.Rows; y++ {
		for x := 0; x < s.Cols; x++ {
			right, ok := boxAt(s, x, y)
			if !ok || glyph(s, right-2, y) != "×" {
				continue
			}
			// The controls take three cells each.
			stop := right - 1
			for stop-3 > x && strings.Contains("−□◇×", strings.TrimSpace(cells(s, y, stop-2, stop+1))) && strings.TrimSpace(cells(s, y, stop-2, stop+1)) != "" {
				stop -= 3
			}
			title := strings.Trim(cells(s, y, x+1, stop+1), "─ ")
			window := Window{Title: title, Rect: term.Rect{X: x, Y: y, W: right - x + 1, H: bottomOf(s, x, y) - y + 1}}
			for _, tab := range tabs {
				if tab.Focused && tab.Title != "" && strings.HasPrefix(title, strings.TrimSuffix(tab.Title, "…")) {
					window.Focused = true
				}
			}
			found = append(found, window)
			x = right
		}
	}
	return found
}

// Find returns the window titled title.
func Find(s term.Snapshot, title string) (Window, bool) {
	for _, w := range Windows(s) {
		if w.Title == title {
			return w, true
		}
	}
	return Window{}, false
}

// Body is the text inside the window's frame, one line per row.
func (w Window) Body(s term.Snapshot) string {
	var lines []string
	for y := w.Rect.Y + 1; y < w.Rect.Y+w.Rect.H-1; y++ {
		lines = append(lines, strings.TrimRight(cells(s, y, w.Rect.X+1, w.Rect.X+w.Rect.W-1), " "))
	}
	return strings.Join(lines, "\n")
}

// MenuEntry is one item of the Start menu.
type MenuEntry struct {
	Label    string
	Shortcut string
	Submenu  bool
	Selected bool
	At       term.Point
}

// StartMenu reads the Start panel under the bar.
func StartMenu(s term.Snapshot) ([]MenuEntry, bool) {
	if !TopBar(s).MenuOpen {
		return nil, false
	}
	right, ok := boxAt(s, 0, 1)
	if !ok {
		return nil, false
	}
	bottom := bottomOf(s, 0, 1)
	var entries []MenuEntry
	var plain term.Color
	if len(s.Cells) > 1 {
		plain = s.Cells[1][0].Bg
	}
	for y := 2; y < bottom; y++ {
		if glyph(s, 0, y) != "│" {
			continue
		}
		inner := strings.TrimSpace(cells(s, y, 1, right))
		if inner == "" || inner == "‹ Back" {
			continue
		}
		entry := MenuEntry{Label: inner, At: term.Point{X: 2, Y: y}, Selected: s.Cells[y][2].Bg != plain}
		if label, hint, found := strings.Cut(inner, "  "); found {
			entry.Label, entry.Shortcut = label, strings.TrimSpace(hint)
		}
		if entry.Shortcut == "›" {
			entry.Shortcut, entry.Submenu = "", true
		}
		entries = append(entries, entry)
	}
	return entries, true
}

// Dialog is a modal card: a framed box without window controls whose first
// row is its title and whose buttons are bracketed.
type Dialog struct {
	Title   string
	Rect    term.Rect
	Lines   []string
	Buttons []string
}

// Dialogs returns the modal cards on screen.
func Dialogs(s term.Snapshot) []Dialog {
	var found []Dialog
	for y := 1; y < s.Rows; y++ {
		for x := 0; x < s.Cols; x++ {
			right, ok := boxAt(s, x, y)
			if !ok || glyph(s, right-2, y) == "×" {
				continue
			}
			bottom := bottomOf(s, x, y)
			d := Dialog{Rect: term.Rect{X: x, Y: y, W: right - x + 1, H: bottom - y + 1}}
			for row := y + 1; row < bottom; row++ {
				line := strings.TrimSpace(cells(s, row, x+1, right))
				d.Lines = append(d.Lines, line)
				for rest := line; ; {
					_, after, open := strings.Cut(rest, "[")
					button, tail, closed := strings.Cut(after, "]")
					if !open || !closed {
						break
					}
					d.Buttons, rest = append(d.Buttons, button), tail
				}
			}
			if len(d.Buttons) == 0 {
				continue
			}
			d.Title = d.Lines[0]
			found = append(found, d)
		}
	}
	return found
}

// FailuresTitle is the title of the shell's window of kept failures.
const FailuresTitle = "Recent failures"

// Failures is what the Recent failures window shows.
type Failures struct {
	Count int
	Lines []string
}

var kept = regexp.MustCompile(`^RECENT FAILURES\s+(\d+) kept$`)

// RecentFailures reads the Recent failures window once it holds the node's
// answer.
func RecentFailures(s term.Snapshot) (Failures, bool) {
	var f Failures
	w, ok := Find(s, FailuresTitle)
	if !ok {
		return f, false
	}
	rows := strings.Split(w.Body(s), "\n")
	head := kept.FindStringSubmatch(strings.TrimSpace(rows[0]))
	if head == nil {
		return f, false
	}
	f.Count, _ = strconv.Atoi(head[1])
	// The last row is the footer.
	for _, row := range rows[1 : len(rows)-1] {
		if line := strings.TrimSpace(row); line != "" {
			f.Lines = append(f.Lines, line)
		}
	}
	return f, true
}

// Background is a cell of the desktop that no window covers.
func Background(s term.Snapshot) (term.Point, bool) {
	windows := Windows(s)
	for y := s.Rows - 1; y > 0; y-- {
		for x := s.Cols - 1; x >= 0; x-- {
			at := term.Point{X: x, Y: y}
			if !slices.ContainsFunc(windows, func(w Window) bool { return w.Rect.Contains(at) }) {
				return at, true
			}
		}
	}
	return term.Point{}, false
}

// Flow is the screen's text with rows joined, for prose the terminal wraps.
func Flow(s term.Snapshot) string {
	var b strings.Builder
	for y := range s.Cells {
		b.WriteString(cells(s, y, 0, s.Cols))
	}
	return b.String()
}

// Locate is the first cell of text inside the window.
func (w Window) Locate(s term.Snapshot, text string) (term.Point, bool) {
	for _, at := range s.Find(text) {
		if w.Rect.Contains(at) {
			return at, true
		}
	}
	return term.Point{}, false
}
