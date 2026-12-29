package journeys

import (
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// needsYou is the stock app the reattaching displays show.
var needsYou = ui.StockApps[1]

// attachedPaint starts a display and checks every frame it shows from its
// start until the running app is loaded.
func (j *journey) attachedPaint(t *testing.T, size term.Size) *bee.Display {
	t.Helper()
	d, err := j.run.Display(size)
	if err != nil {
		t.Fatal(err)
	}
	loaded := j.see(t, d, "attach "+size.String(), ui.Loaded(needsYou))
	j.everyFrame(t, d.History(), 0, loaded, needsYou, "attach "+size.String())
	return d
}

// Every frame of a window restored by a restart is laid out for the window.
func TestRestartPaint(t *testing.T) {
	j := start(t, "restart-paint")
	d := j.display(t, bootSize)
	j.do(t, d, "open Needs you", choose(t, d, needsYou.Name), ui.Loaded(needsYou))
	j.quit(t, d)
	j.quit(t, j.attachedPaint(t, bootSize))
}

// Every frame of a running window shown by a display of another size is laid
// out for that display's window.
func TestOtherSizePaint(t *testing.T) {
	j := start(t, "other-size-paint")
	ctx := deadline(t)
	if err := j.run.HiveInit(ctx); err != nil {
		t.Fatal(err)
	}
	node, err := j.run.Node()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := node.WaitLine(ctx, "is running"); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	j.do(t, d, "open Needs you", choose(t, d, needsYou.Name), ui.Loaded(needsYou))
	j.quit(t, d)
	j.quit(t, j.attachedPaint(t, atlasSizes[0]))
	if err := node.Stop(ctx); err != nil {
		t.Error(err)
	}
}
