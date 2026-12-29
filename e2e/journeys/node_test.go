package journeys

import (
	"testing"
)

// A headless node serves the displays of its folder once the machine has a
// hive.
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
	j.stockStart(t, d)
	j.quit(t, d)
	// The node keeps running when its display quits.
	again := j.display(t, bootSize)
	j.quit(t, again)
	if err := node.Stop(ctx); err != nil {
		t.Error(err)
	}
}
