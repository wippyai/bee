package ui

import (
	"fmt"
	"strings"

	"github.com/wippyai/bee/e2e/term"
)

// Faults checks the composition of a newly opened window that nothing covers.
func Faults(s term.Snapshot, w Window) []string {
	var faults []string
	report := func(format string, args ...any) { faults = append(faults, fmt.Sprintf(format, args...)) }
	left, top := w.Rect.X, w.Rect.Y
	right, bottom := left+w.Rect.W-1, top+w.Rect.H-1
	for _, control := range []string{"−", "□", "×"} {
		if !strings.Contains(cells(s, top, left, right+1), control) {
			report("the frame lacks the %s control", control)
		}
	}
	switch {
	case w.Title == "":
		report("the window has no title")
	case strings.Contains(w.Title, "…"):
		report("the title %q is cut", w.Title)
	}
	for y := top + 1; y < bottom; y++ {
		if glyph(s, left, y) != "│" {
			report("the left border is broken at row %d: %q", y, glyph(s, left, y))
		}
		if glyph(s, right, y) != "│" {
			report("the right border is broken at row %d: %q", y, glyph(s, right, y))
		}
	}
	if glyph(s, left, bottom) != "╰" || glyph(s, right, bottom) != "╯" {
		report("the bottom corners are missing at row %d", bottom)
	} else if line := cells(s, bottom, left+1, right); strings.Trim(line, "─") != "" {
		report("the bottom border is broken: %q", line)
	}
	if width, height := leastWindow(s); w.Rect.W < width || w.Rect.H < height {
		report("the window is cramped: %dx%d where the display holds %dx%d", w.Rect.W, w.Rect.H, width, height)
	}
	body := w.Body(s)
	if strings.Contains(w.footer(s), "…") {
		report("the footer is cut: %q", strings.TrimSpace(w.footer(s)))
	}
	if strings.TrimSpace(body) == "" {
		report("the window is empty")
	}
	for _, bad := range []string{"�", "View unavailable"} {
		if strings.Contains(body, bad) {
			report("the window shows %q", bad)
		}
	}
	return faults
}
