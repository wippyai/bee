package journeys

import (
	"errors"
	"testing"

	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// The window of a start that fails names the key that closes it, and that key
// leaves Bee running: Ctrl+Q is Bee's own.
func TestFailedStartWindow(t *testing.T) {
	j := start(t, "failed-start-window")
	d, err := j.run.Display(bootSize, "agent", "bee.driver.none.profiles:default_window")
	if err != nil {
		t.Fatal(err)
	}
	failed := j.see(t, d, "the start fails", term.HasText("Agent launch failed"))
	var stated error
	if !failed.Contains("Esc closes") || failed.Contains("Ctrl+Q closes") {
		stated = errors.New("the failed start offers another key than Esc")
	}
	j.expect(t, "the failed start states its key", failed, stated)
	j.do(t, d, "Esc closes the window", key(d, "esc"), ui.NoWindows())
	j.quit(t, d)
}
