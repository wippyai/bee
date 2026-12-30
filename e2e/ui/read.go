package ui

import (
	"strings"

	"github.com/wippyai/bee/e2e/term"
)

// The size classes of a canvas, as bee.ui.frame names them.
const (
	Narrow   = "narrow"
	Compact  = "compact"
	Standard = "standard"
	Wide     = "wide"
)

// SizeClass is the class of a canvas of width by height cells.
func SizeClass(width, height int) string {
	switch {
	case width >= 160 && height >= 48:
		return Wide
	case width >= 120 && height >= 36:
		return Standard
	case width >= 80 && height >= 24:
		return Compact
	}
	return Narrow
}

// SelectedRows are the rows of the window that carry the selection marker: a
// "›" after a blank or the frame and directly before the row's content.
func (w Window) SelectedRows(s term.Snapshot) []string {
	var rows []string
	for y := w.Rect.Y + 1; y < w.Rect.Y+w.Rect.H-1; y++ {
		for x := w.Rect.X + 1; x < w.Rect.X+w.Rect.W-1; x++ {
			before, after := glyph(s, x-1, y), glyph(s, x+1, y)
			if glyph(s, x, y) == "›" && (before == " " || before == "│") && after != " " && after != "│" {
				rows = append(rows, strings.TrimSpace(cells(s, y, x+1, w.Rect.X+w.Rect.W-1)))
				break
			}
		}
	}
	return rows
}

// Truncated are the rows of the window that cut their text with "…".
func (w Window) Truncated(s term.Snapshot) []string {
	var rows []string
	for _, line := range strings.Split(w.Body(s), "\n") {
		if strings.Contains(line, "…") {
			rows = append(rows, strings.TrimSpace(line))
		}
	}
	return rows
}

func (w Window) footer(s term.Snapshot) string {
	lines := strings.Split(w.Body(s), "\n")
	return lines[len(lines)-1]
}

// HelpHint reports the shared footer's "? help" hint.
func (w Window) HelpHint(s term.Snapshot) bool { return strings.HasSuffix(w.footer(s), "? help") }

// Overflow reports the footer's More button, which holds the actions that do
// not fit the row.
func (w Window) Overflow(s term.Snapshot) bool {
	footer := w.footer(s)
	return strings.Contains(footer, "F10 More") || strings.Contains(footer, " More ")
}

// The sizes a display opens a window at, from src/shell/model.lua: never below
// the compact frame when the display holds one, else the default size, clamped
// to the display under its bar.
func leastWindow(s term.Snapshot) (width, height int) {
	area := s.Rows - 1
	width, height = 64, 20
	if s.Cols >= 80 && area >= 24 {
		width, height = 80, 24
	}
	return min(width, s.Cols), min(height, area)
}

// Regions names the parts of a frame the harness reads, for an annotated PNG.
func Regions(s term.Snapshot) []term.Outline {
	var marks []term.Outline
	if TopBar(s).Present {
		marks = append(marks, term.Outline{Rect: term.Rect{W: s.Cols, H: 1}, Name: "bar"})
	}
	for _, w := range Windows(s) {
		marks = append(marks, term.Outline{Rect: w.Rect, Name: "window " + w.Title})
	}
	for _, d := range Dialogs(s) {
		marks = append(marks, term.Outline{Rect: d.Rect, Name: "dialog " + d.Title})
	}
	return marks
}

// Prose is the text of the window titled title in one line, framed or
// maximized. A maximized window has no frame: it fills the screen under the
// bar, and its tab carries the maximized marker.
func Prose(s term.Snapshot, title string) (string, bool) {
	if w, ok := Find(s, title); ok {
		return w.Prose(s), true
	}
	if len(Windows(s)) != 0 {
		return "", false
	}
	for _, tab := range TopBar(s).Tabs {
		name, maximized := strings.CutPrefix(tab.Title, "▣ ")
		if maximized && strings.HasPrefix(title, strings.TrimSuffix(name, "…")) {
			_, below, _ := strings.Cut(s.Text(), "\n")
			return strings.Join(strings.Fields(below), " "), true
		}
	}
	return "", false
}
