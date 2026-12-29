package journeys

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// reportSize makes every shell of the run print the terminal size it starts
// with, which is what a terminal window's first paint is laid out for.
func (j *journey) reportSize(t *testing.T) {
	t.Helper()
	for _, name := range []string{".bashrc", ".profile"} {
		content := "PS1='" + ui.ShellPrompt + " '\nstty size\n"
		if err := os.WriteFile(filepath.Join(j.run.Home, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// layout reports why the content a window shows is laid out for a size other
// than the window's own. A window without content yet has no layout.
func layout(app ui.App, s term.Snapshot) error {
	w, ok := ui.Find(s, app.Name)
	if !ok {
		return nil
	}
	body := w.Body(s)
	if strings.TrimSpace(body) == "" {
		return nil
	}
	if !app.Footer {
		if size := fmt.Sprintf("%d %d", w.Rect.H-2, w.Rect.W-2); !strings.Contains(body, size) {
			return fmt.Errorf("the shell of a %s window starts at another size: %q", size, strings.TrimSpace(body))
		}
		return nil
	}
	lines := strings.Split(body, "\n")
	last := lines[len(lines)-1]
	// The shared footer is the window's last row and its help hint ends two
	// columns short of the right border.
	if !strings.HasSuffix(last, "? help") || utf8.RuneCountInString(last) < w.Rect.W-4 {
		return fmt.Errorf("content is laid out for another size than %dx%d: the last row is %q", w.Rect.W-2, w.Rect.H-2, last)
	}
	return nil
}

// firstPaint opens app from Start and checks every frame from the click that
// opens it until it is loaded.
func (j *journey) firstPaint(t *testing.T, d *bee.Display, app ui.App, size term.Size) {
	t.Helper()
	action := "open " + app.Name + " " + size.String()
	mark, err := ui.Choose(deadline(t), d.Terminal, app.Name)
	var loaded term.Snapshot
	if err == nil {
		loaded, err = d.WaitFor(deadline(t), ui.Loaded(app), term.Transition(mark))
	}
	history := d.History()
	j.check(t, d, action, loaded, err)
	if len(history) > 0 && history[0].Generation > mark.Generation+1 {
		t.Fatalf("the frames between the click and the loaded window exceed the history: %d > %d", history[0].Generation, mark.Generation+1)
	}
	for _, frame := range history {
		if frame.Generation <= mark.Generation || frame.Generation > loaded.Generation {
			continue
		}
		if fault := layout(app, frame); fault != nil {
			entry, recordErr := j.run.Record.Frame("first paint of "+app.Name+" "+size.String(), frame, fault)
			if recordErr != nil {
				t.Fatal(recordErr)
			}
			t.Errorf("first paint of %s at %s: %v\nframe %s", app.Name, size, fault, entry.Files.PNG)
			return
		}
	}
}

// Every frame a new window shows is laid out for the window's own size.
func TestFirstPaint(t *testing.T) {
	j := start(t, "first-paint")
	j.reportSize(t)
	sizes := atlasSizes[:2]
	d := j.display(t, sizes[0])
	for i, size := range sizes {
		if i > 0 {
			j.resize(t, d, size)
		}
		for _, app := range ui.StockApps {
			t.Run(size.String()+"/"+app.Name, func(t *testing.T) {
				j.firstPaint(t, d, app, size)
				j.do(t, d, "close "+app.Name+" "+size.String(), key(d, "ctrl+w"), ui.NoWindows())
			})
		}
	}
	j.quit(t, d)
}
