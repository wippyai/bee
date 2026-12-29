package journeys

import (
	"errors"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// The sizes cover every size class of the display: 80x24 is the smallest that
// holds a compact window, and 60x18 is narrow, below every breakpoint. The
// product defines no smaller minimum and no notice for a small terminal.
var atlasSizes = []term.Size{{Cols: 100, Rows: 30}, {Cols: 150, Rows: 42}, {Cols: 220, Rows: 60},
	{Cols: 80, Rows: 24}, {Cols: 60, Rows: 18}}

// resize waits for the desktop the product draws at the new size.
func (j *journey) resize(t *testing.T, d *bee.Display, size term.Size) {
	t.Helper()
	mark, err := d.Resize(size)
	var frame term.Snapshot
	if err == nil {
		// The bar's workspace button ends at the right edge of the new width.
		frame, err = d.WaitFor(deadline(t), term.Where("the desktop at "+size.String(), func(s term.Snapshot) bool {
			return s.Cols == size.Cols && ui.TopBar(s).Desktop != "" && strings.HasSuffix(s.Row(0), "▾") &&
				len([]rune(s.Row(0))) == size.Cols-1
		}), term.After(mark))
	}
	j.check(t, d, "resize to "+size.String(), frame, err)
}

func TestStockApps(t *testing.T) {
	j := start(t, "stock-apps")
	d := j.display(t, atlasSizes[0])
	for i, size := range atlasSizes {
		if i > 0 {
			j.resize(t, d, size)
		}
		for _, app := range ui.StockApps {
			t.Run(size.String()+"/"+app.Name, func(t *testing.T) {
				frame := j.do(t, d, "open "+app.Name+" "+size.String(), choose(t, d, app.Name), ui.Loaded(app))
				window, _ := ui.Find(frame, app.Name)
				var err error
				if faults := ui.Faults(frame, window); len(faults) > 0 {
					err = errors.New(strings.Join(faults, "; "))
				} else if !window.Focused {
					err = errors.New("the new window does not hold the focus")
				}
				if err != nil {
					entry, _ := j.run.Record.Frame("composition "+app.Name+" "+size.String(), frame, err)
					t.Errorf("composition of %s at %s: %v\nframe %s", app.Name, size, err, bee.HostPath(entry.Files.PNG))
				}
				if app.Name == "Needs you" {
					j.do(t, d, "U shows your access "+size.String(), key(d, "u"), ui.WindowShows(app.Name, "YOUR ACCESS"))
				}
				j.do(t, d, "close "+app.Name+" "+size.String(), key(d, "ctrl+w"), ui.NoWindows())
			})
			if t.Failed() {
				// A window left open would fail every later step for the same cause.
				if len(ui.Windows(d.Screen())) > 0 {
					t.FailNow()
				}
			}
		}
	}
	j.quit(t, d)
}
