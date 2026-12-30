package journeys

import (
	"fmt"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// agyTitle is the window of the first agy session of the built-in profile.
const agyTitle = "agy · Antigravity CLI"

// startAgy starts a window of the built-in agy profile, which the profile list
// offers first.
func (j *journey) startAgy(t *testing.T, d *bee.Display) term.Snapshot {
	t.Helper()
	j.openApp(t, d, "Agents", "SESSIONS")
	j.do(t, d, "N lists the profiles", key(d, "n"), ui.WindowShows("Agents", "PROFILES", "›Antigravity CLI"))
	j.do(t, d, "choose Antigravity CLI", key(d, "enter"), ui.WindowShows("Agents", "START AGENT", agyTitle))
	return j.do(t, d, "start agy", key(d, "enter"), ui.WindowShows(agyTitle, stub.Ready("agy")))
}

// tell types a line into the agy window and waits for what it shows.
func (j *journey) tell(t *testing.T, d *bee.Display, action, line string, shows ...string) term.Snapshot {
	t.Helper()
	return j.tellIn(t, d, agyTitle, action, line, shows...)
}

// tellIn is tell for the window titled title.
func (j *journey) tellIn(t *testing.T, d *bee.Display, title, action, line string, shows ...string) term.Snapshot {
	t.Helper()
	j.write(t, d, action, line)
	return j.do(t, d, action, key(d, "enter"), atPromptOf(title, shows...))
}

// write types a line into the agy window and waits until it is echoed.
func (j *journey) write(t *testing.T, d *bee.Display, action, line string) {
	t.Helper()
	mark, err := d.Type(line)
	if err == nil {
		_, err = d.WaitFor(deadline(t), ui.FocusedPrints("> "+line), term.After(mark))
	}
	if err != nil {
		j.check(t, d, action+": type", d.Screen(), err)
	}
}

// atPrompt holds when the agy window has printed every one of texts and the stub
// waits at its prompt again, so that what is typed next follows its answer.
func atPrompt(texts ...string) term.Predicate { return atPromptOf(agyTitle, texts...) }

func atPromptOf(title string, texts ...string) term.Predicate {
	shows := ui.WindowPrints(title, texts...)
	return term.Predicate{Name: shows.Name + " at the prompt", Check: func(s term.Snapshot) (bool, string) {
		ok, observed := shows.Check(s)
		if !ok {
			return ok, observed
		}
		w, _ := ui.Find(s, title)
		last := lastLine(w.Body(s))
		return last == ">", fmt.Sprintf("the last line is %q", last)
	}}
}

// atEcho holds when the focused window shows text the person sent it.
func atEcho(text string) term.Predicate { return ui.FocusedPrints(text) }

func lastLine(body string) string {
	lines := strings.Split(strings.TrimRight(body, " \n"), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}
