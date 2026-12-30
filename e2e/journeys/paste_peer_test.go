package journeys

import (
	"fmt"
	"regexp"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// conversation is the window of the other bee's session, named by its title.
const conversation = agyTitle + " · call session_list {}"

// sessionRef is the reference of a session, which names its bee first.
var sessionRef = regexp.MustCompile(`bs:([^:"]+):[^:"]+:[0-9a-f-]+`)

// A long paste into the message draft for an agent on another bee shows as one
// chip, which opens read-only, and the message carries the whole text.
func TestPasteIntoPeerSession(t *testing.T) {
	j := start(t, "paste-peer")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.hive(t)
	beta, err := j.run.Folder("beta")
	if err != nil {
		t.Fatal(err)
	}
	size := term.Size{Cols: 150, Rows: 42}
	here := j.open(t, j.run.Project, size)
	there := j.open(t, beta, size)

	j.run.Record.Phase("peer")
	j.startAgy(t, there)
	listed := j.tell(t, there, "the agent there names its session", "call session_list {}", "session_list ok")
	w, _ := ui.Find(listed, agyTitle)
	ref := sessionRef.FindStringSubmatch(w.Printed(listed))
	if ref == nil {
		j.check(t, there, "read the session", listed, fmt.Errorf("the list names no session"))
	}
	// The call of an agent here asks the person there to allow this bee.
	j.startAgy(t, here)
	j.tell(t, here, "the agent here writes to it",
		fmt.Sprintf(`call session_send {"node":%q,"session":%q,"input":"hi","operation_key":"ask"}`, ref[1], ref[0]),
		"session_send failed", "Needs you holds the request")
	j.closeWindow(t, here)
	j.see(t, there, "the person there is asked", term.HasText("1 Needs you"))
	j.do(t, there, "F4 opens Needs you", key(there, "f4"), ui.WindowReads("Needs you", "Allow agents from e2e to use sessions here?"))
	j.do(t, there, "Enter opens the question", key(there, "enter"), ui.WindowReads("Needs you", "Choose what they may do and for how long.", "A Answer"))
	j.do(t, there, "A answers with the access the agent asks for preselected", key(there, "a"),
		ui.WindowReads("Needs you", "AGENT ALLOWANCES", "Machine e2e", "Access Message and await", "Duration 1 hour", "Action Allow"))
	j.do(t, there, "Ctrl+S allows", key(there, "ctrl+s"), ui.WindowReads("Needs you", "may message and await sessions here"))
	j.closeWindow(t, there)

	j.run.Record.Phase("draft")
	j.openApp(t, here, "Agents", "SESSIONS")
	j.see(t, here, "the other bee's agent is listed", ui.WindowShows("Agents", "2 sessions", "Bee · This bee"))
	j.do(t, here, "select the agent of the other bee", key(here, "down"), ui.RowShows("Agents", "›", "call session_list"))
	j.do(t, here, "Enter opens its conversation", key(here, "enter"), ui.WindowShows(conversation, "Conversation · "))

	lines := []string{"line 1 of a pasted log FIRST-4R"}
	for n := 2; n < 200; n++ {
		lines = append(lines, fmt.Sprintf("line %d of a pasted log with some padding text", n))
	}
	lines = append(lines, "line 200 of a pasted log LAST-6M")
	text := strings.Join(lines, "\n")
	draft := j.do(t, here, "paste 200 lines", func() (term.Mark, error) { return here.Paste(text) },
		ui.WindowShows(conversation, "Pasted text #1 · 200 lines · "))
	var spread error
	if draft.Contains("line 2 of a pasted log") {
		spread = fmt.Errorf("the draft shows the pasted text")
	}
	j.check(t, here, "the draft holds one chip", draft, spread)

	j.run.Record.Phase("preview")
	j.do(t, here, "Left selects the chip", key(here, "left"), ui.WindowReads(conversation, "Enter shows pasted text #1"))
	j.do(t, here, "Enter shows it read-only", key(here, "enter"), ui.WindowShows(conversation, "read-only", "FIRST-4R"))
	j.do(t, here, "Esc returns to the draft", key(here, "esc"), ui.WindowShows(conversation, "Conversation · ", "Pasted text #1"))

	j.run.Record.Phase("send")
	if _, err := here.Key("end"); err != nil {
		t.Fatal(err)
	}
	j.do(t, here, "Enter sends the message", key(here, "enter"), ui.WindowReads(conversation, "agy stub received 200 lines"))
	j.see(t, there, "the agent receives the whole text", ui.WindowPrints(agyTitle, stub.Pasted("agy", text)))
}
