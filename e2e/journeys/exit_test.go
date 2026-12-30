package journeys

import (
	"fmt"
	"testing"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// An agent CLI that ends with a failure in the middle of its work leaves a
// session that says so and starts again on its next message.
func TestAgentExit(t *testing.T) {
	j := start(t, "agent-exit")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "coordinator")
	j.grant(t, d, client, "sessions", "Manage agent sessions", "bee.mcp:sessions")
	j.startAgy(t, d)
	refs := j.sessionRefs(t, d, client)
	if len(refs) != 1 {
		t.Fatalf("sessions %q", refs)
	}
	session := jsonValue(t, refs[0])
	running := j.stubProcess(t, "agy")

	j.run.Record.Phase("exit")
	j.tell(t, d, "the agent works", "busy", "agy stub busy")
	j.write(t, d, "the agent ends", "exit 3")
	if _, err := d.Key("enter"); err != nil {
		t.Fatal(err)
	}
	err := j.run.AwaitExit(deadline(t), running)
	j.check(t, d, "the agent process has exited", d.Screen(), err)
	// The window the agent ran in is the list of sessions again.
	j.see(t, d, "the window returns to the sessions, which says the session stopped",
		ui.RowShows("Agents", "Antigravity CLI", "stopped · resumes on its next message"))
	j.see(t, d, "the row says how the work ended", ui.WindowReads("Agents", "✗ interactive process exited without a proven Work result"))

	// An agent that ends is no failure of a service or a start: Bee keeps no
	// entry for it.
	j.run.Record.Phase("failures")
	listed := j.do(t, d, "Recent failures opens", choose(t, d, "Recent failures"), term.Where("the panel", func(s term.Snapshot) bool {
		_, open := ui.RecentFailures(s)
		return open
	}))
	var kept error
	if failures, _ := ui.RecentFailures(listed); failures.Count != 0 {
		kept = fmt.Errorf("Recent failures holds %d entries", failures.Count)
	}
	j.check(t, d, "Recent failures has no entry", listed, kept)
	j.do(t, d, "Esc closes the panel", key(d, "esc"), ui.WindowShows("Agents", "SESSIONS"))

	j.run.Record.Phase("again")
	j.call(t, d, client, "session_send", map[string]any{"session": session, "input": "after the exit", "operation_key": "again"})
	j.see(t, d, "the message starts it again", ui.RowShows("Agents", "succeeded"))
	j.do(t, d, "open the view", key(d, "enter"), ui.FocusedPrints(stub.Reply("agy", ""), "after the exit"))
}
