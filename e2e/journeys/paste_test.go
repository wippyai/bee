package journeys

import (
	"fmt"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
)

// A long paste into an agent window reaches the agent whole, as one prompt.
func TestPasteIntoAgentWindow(t *testing.T) {
	j := start(t, "paste")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	j.startAgy(t, d)

	lines := []string{"line 1 of a pasted log FIRST-7Q"}
	for n := 2; n < 200; n++ {
		lines = append(lines, fmt.Sprintf("line %d of a pasted log with some padding text", n))
	}
	lines = append(lines, "line 200 of a pasted log LAST-9K")
	text := strings.Join(lines, "\n")

	j.do(t, d, "paste 200 lines", func() (term.Mark, error) { return d.Paste(text) }, atEcho("LAST-9K"))
	j.do(t, d, "enter sends it as one prompt", key(d, "enter"), atPrompt(stub.Pasted("agy", text)))
}
