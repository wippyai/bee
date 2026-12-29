package journeys

import (
	"slices"
	"testing"

	"github.com/wippyai/bee/e2e/ui"
)

// A headless node serves the displays of its folder once the machine has a
// hive. Such a display is a client of the node and offers no Recent failures,
// which only a node's own shell shows.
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
	client := slices.DeleteFunc(slices.Clone(ui.StartEntries), func(label string) bool { return label == "Recent failures" })
	d := j.display(t, bootSize)
	j.offersInStart(t, d, client)
	j.quit(t, d)
	// The node keeps running when its display quits.
	again := j.display(t, bootSize)
	j.offersInStart(t, again, client)
	j.quit(t, again)
	if err := node.Stop(ctx); err != nil {
		t.Error(err)
	}
}
