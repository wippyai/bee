package journeys

import (
	"errors"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/term"
)

// A headless node outside a hive has no transport a display reaches it by. Its
// announcement says so and names the step that lets displays attach, and
// following that step works.
func TestHeadlessNodeWithoutHive(t *testing.T) {
	j := start(t, "node-without-hive")
	ctx := deadline(t)
	node, err := j.run.Node()
	if err != nil {
		t.Fatal(err)
	}
	announced, err := node.WaitLine(ctx, "is running")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(announced, "bee hive init") || strings.Contains(announced, "open displays with bee in this folder") {
		t.Fatalf("a node outside a hive announces %q", announced)
	}

	refused, err := j.run.Display(bootSize)
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, refused, "bee beside a node outside a hive is refused", term.HasText("is not in a hive"))
	code, err := refused.Wait(ctx)
	if err == nil && code == 0 {
		err = errors.New("bee exits 0 without showing the node")
	}
	j.check(t, refused, "the refusal ends bee with a failure", refused.Screen(), err)

	if err := j.run.HiveInit(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := node.WaitLine(ctx, "open displays with bee in this folder"); err != nil {
		t.Fatalf("after bee hive init: %v", err)
	}
	d := j.display(t, bootSize)
	j.quit(t, d)
	if err := node.Stop(ctx); err != nil {
		t.Error(err)
	}
}
