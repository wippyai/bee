package journeys

import (
	"errors"
	"testing"

	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// A headless node serves the displays of its folder once the machine has a
// hive. Such a display is a client of the node and offers no Recent failures,
// which only a node's own shell shows: its Processes says where they are.
func TestHeadlessNode(t *testing.T) {
	j := start(t, "node")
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
	j.offersInStart(t, d, ui.StartEntries)
	j.do(t, d, "close Start", key(d, "esc"), ui.StartClosed())
	menu := j.onDesktopMenu(t, d)
	var offered error
	if _, found := ui.ContextMenuEntry(menu, ui.FailuresTitle); found {
		offered = errors.New("a client display offers Recent failures on its desktop menu")
	}
	j.expect(t, "the desktop menu offers no Recent failures", menu, offered)
	j.do(t, d, "close the menu", key(d, "esc"), term.Where("no menu", func(s term.Snapshot) bool { return !s.Contains("Restore windows") }))
	j.openApp(t, d, "Processes", "PROCESSES", "shown on the node's own display")
	if _, err := d.Key("f"); err != nil {
		t.Fatal(err)
	}
	// Processes takes its keys in order: the pause follows the answer to F.
	asked := j.do(t, d, "F opens nothing", key(d, "p"), ui.WindowShows("Processes", "Paused", "shown on the node's own display"))
	var opened error
	if _, found := ui.Find(asked, ui.FailuresTitle); found || asked.Contains("Recent failures (") {
		opened = errors.New("a client display shows failures")
	}
	j.expect(t, "no window opens and no count shows", asked, opened)
	j.closeWindow(t, d)
	j.quit(t, d)
	// The node keeps running when its display quits.
	again := j.display(t, bootSize)
	j.offersInStart(t, again, ui.StartEntries)
	j.quit(t, again)
	if err := node.Stop(ctx); err != nil {
		t.Error(err)
	}
}
