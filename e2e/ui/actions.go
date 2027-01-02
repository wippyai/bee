package ui

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/wippyai/bee/e2e/term"
)

// Desktop holds when the display shows its desktop.
func Desktop() term.Predicate {
	return term.Where("Bee's desktop", func(s term.Snapshot) bool {
		bar := TopBar(s)
		return bar.Present && bar.Desktop != ""
	})
}

// StartOpen holds when the Start menu is open and drawn.
func StartOpen() term.Predicate {
	return term.Predicate{Name: "the open Start menu", Check: func(s term.Snapshot) (bool, string) {
		entries, ok := StartMenu(s)
		return ok && len(entries) > 0, fmt.Sprintf("open=%t entries=%d", ok, len(entries))
	}}
}

// StartClosed holds when the desktop shows no Start menu.
func StartClosed() term.Predicate {
	return term.Where("the closed Start menu", func(s term.Snapshot) bool {
		bar := TopBar(s)
		return bar.Present && !bar.MenuOpen
	})
}

func titles(s term.Snapshot) string {
	var names []string
	for _, w := range Windows(s) {
		names = append(names, w.Title)
	}
	return "windows " + strings.Join(names, ", ")
}

// WindowShows holds when the window titled title shows every one of texts.
func WindowShows(title string, texts ...string) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("window %q showing %q", title, texts), Check: func(s term.Snapshot) (bool, string) {
		w, ok := Find(s, title)
		if !ok {
			return false, titles(s)
		}
		body := w.Body(s)
		for _, text := range texts {
			if !strings.Contains(body, text) {
				return false, fmt.Sprintf("window %q lacks %q", title, text)
			}
		}
		return true, "shown"
	}}
}

// NoWindows holds when the desktop shows no window.
func NoWindows() term.Predicate {
	return term.Predicate{Name: "a desktop without windows", Check: func(s term.Snapshot) (bool, string) {
		bar := TopBar(s)
		return bar.Present && len(bar.Tabs) == 0 && len(Windows(s)) == 0, titles(s)
	}}
}

// OpenStart opens the Start menu unless it is open.
func OpenStart(ctx context.Context, t *term.Terminal) (term.Snapshot, error) {
	if ok, _ := StartOpen().Check(t.Screen()); ok {
		return t.Screen(), nil
	}
	mark, err := t.Key("f1")
	if err != nil {
		return t.Screen(), err
	}
	return t.WaitFor(ctx, StartOpen(), term.Transition(mark))
}

// Choose opens the Start menu and follows path through it, one label per
// level, clicking each entry. It returns the point the last click was sent at.
func Choose(ctx context.Context, t *term.Terminal, path ...string) (term.Mark, error) {
	frame, err := OpenStart(ctx, t)
	if err != nil {
		return term.Mark{}, err
	}
	var mark term.Mark
	for level, label := range path {
		entries, _ := StartMenu(frame)
		i := slices.IndexFunc(entries, func(e MenuEntry) bool { return e.Label == label })
		if i < 0 {
			return mark, fmt.Errorf("the Start menu has no entry %q: %v", label, Labels(entries))
		}
		if mark, err = t.Click(entries[i].At, term.Left); err != nil {
			return mark, err
		}
		if level < len(path)-1 {
			next := term.Where("the submenu of "+label, func(s term.Snapshot) bool { return strings.Contains(s.Text(), "‹ Back") })
			if frame, err = t.WaitFor(ctx, next, term.Transition(mark)); err != nil {
				return mark, err
			}
		}
	}
	if len(path) == 0 {
		return mark, errors.New("name a Start menu entry")
	}
	return mark, nil
}

// DesktopMenuEntry is the cell of the entry label in the context menu a right
// click on the background opens.
func DesktopMenuEntry(s term.Snapshot, label string) (term.Point, bool) {
	for _, at := range s.Find(label) {
		if at.Y > 0 && glyph(s, at.X-2, at.Y) == "│" {
			return at, true
		}
	}
	return term.Point{}, false
}

// Labels are the labels of the entries.
func Labels(entries []MenuEntry) []string {
	labels := make([]string, len(entries))
	for i, e := range entries {
		labels[i] = e.Label
	}
	return labels
}

// Prose is the window's text with wrapped rows joined by one blank, for
// sentences the window wraps.
func (w Window) Prose(s term.Snapshot) string {
	return strings.Join(strings.Fields(w.Body(s)), " ")
}

// WindowReads holds when the window titled title says every one of sentences,
// however it wraps them.
func WindowReads(title string, sentences ...string) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("window %q reading %q", title, sentences), Check: func(s term.Snapshot) (bool, string) {
		w, ok := Find(s, title)
		if !ok {
			return false, titles(s)
		}
		prose := w.Prose(s)
		for _, sentence := range sentences {
			if !strings.Contains(prose, sentence) {
				return false, fmt.Sprintf("window %q does not read %q: %s", title, sentence, prose)
			}
		}
		return true, "read"
	}}
}

// StartOffers holds when the open Start menu has an entry labelled label.
func StartOffers(label string, offered bool) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("Start offering %q: %t", label, offered), Check: func(s term.Snapshot) (bool, string) {
		entries, open := StartMenu(s)
		labels := Labels(entries)
		return open && len(entries) > 0 && slices.Contains(labels, label) == offered, fmt.Sprintf("open=%t entries=%q", open, labels)
	}}
}

// RowShows holds when a row of the window titled title holds every one of
// parts.
func RowShows(title string, parts ...string) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("a row of %q with %q", title, parts), Check: func(s term.Snapshot) (bool, string) {
		w, ok := Find(s, title)
		if !ok {
			return false, titles(s)
		}
		body := w.Body(s)
		for _, line := range strings.Split(body, "\n") {
			if !slices.ContainsFunc(parts, func(part string) bool { return !strings.Contains(line, part) }) {
				return true, "shown"
			}
		}
		return false, fmt.Sprintf("window %q has no such row: %s", title, strings.Join(strings.Fields(body), " "))
	}}
}

// Printed is the window's rows joined without breaks, for text a program
// printed that the terminal wraps at the frame.
func (w Window) Printed(s term.Snapshot) string {
	var b strings.Builder
	for y := w.Rect.Y + 1; y < w.Rect.Y+w.Rect.H-1; y++ {
		b.WriteString(cells(s, y, w.Rect.X+1, w.Rect.X+w.Rect.W-1))
	}
	return b.String()
}

// WindowPrints holds when the program in the window titled title has printed
// every one of texts.
func WindowPrints(title string, texts ...string) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("window %q printing %q", title, texts), Check: func(s term.Snapshot) (bool, string) {
		w, ok := Find(s, title)
		if !ok {
			return false, titles(s)
		}
		printed := w.Printed(s)
		for _, text := range texts {
			if !strings.Contains(printed, text) {
				return false, fmt.Sprintf("window %q has not printed %q", title, text)
			}
		}
		return true, "printed"
	}}
}

// FocusedPrints holds when the focused window's program has printed every one
// of texts.
func FocusedPrints(texts ...string) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("the focused window printing %q", texts), Check: func(s term.Snapshot) (bool, string) {
		for _, w := range Windows(s) {
			if !w.Focused {
				continue
			}
			printed := w.Printed(s)
			for _, text := range texts {
				if !strings.Contains(printed, text) {
					return false, fmt.Sprintf("window %q has not printed %q", w.Title, text)
				}
			}
			return true, "printed"
		}
		return false, "no focused window: " + titles(s)
	}}
}
