package journeys

import (
	"fmt"
	"testing"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/ui"
)

// Messages to an agent window arrive without a person, wait while it works,
// and resume it after Bee restarts; the session list names what it does.
func TestSessions(t *testing.T) {
	j := start(t, "sessions")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "coordinator")
	j.grant(t, d, client, "sessions", "Manage agent sessions", "bee.mcp:sessions")
	j.startAgy(t, d)

	listed := j.call(t, d, client, "session_list", map[string]any{})
	items, _ := listed["items"].([]any)
	if len(items) != 1 {
		j.check(t, d, "one session is listed", d.Screen(), fmt.Errorf("sessions %v", listed))
	}
	ref := items[0].(map[string]any)["session"]
	sent := 0
	send := func(text string) {
		t.Helper()
		sent++
		j.call(t, d, client, "session_send", map[string]any{"session": ref, "input": text, "operation_key": fmt.Sprintf("message-%d", sent)})
	}

	j.run.Record.Phase("idle")
	send("first note")
	j.see(t, d, "a message to the idle window is typed in", ui.WindowReads(agyTitle, stub.Reply("agy", ""), "first note"))
	j.closeWindow(t, d)
	j.openApp(t, d, "Agents", "1 session")
	j.see(t, d, "the session is idle", ui.RowShows("Agents", "Antigravity CLI", "idle"))

	j.run.Record.Phase("busy")
	j.do(t, d, "open the view again", key(d, "enter"), ui.WindowShows(agyTitle, "first note"))
	j.tell(t, d, "the agent works", "busy", "agy stub busy")
	j.openApp(t, d, "Agents", "1 session")
	j.see(t, d, "the session is working", ui.RowShows("Agents", "Antigravity CLI", "working"))
	send("second note")
	j.see(t, d, "one message waits", ui.RowShows("Agents", "Antigravity CLI", "working · 1 queued"))
	send("third note")
	j.see(t, d, "two messages wait", ui.RowShows("Agents", "Antigravity CLI", "working · 2 queued"))
	j.do(t, d, "open the view", key(d, "enter"), ui.WindowShows(agyTitle, "agy stub busy"))
	frame := j.tell(t, d, "the agent finishes and takes both", "done", "agy stub is free", "third note")
	w, _ := ui.Find(frame, agyTitle)
	var order error
	second, okSecond := w.Locate(frame, "second note")
	third, okThird := w.Locate(frame, "third note")
	if !okSecond || !okThird || second.Y >= third.Y {
		order = fmt.Errorf("the messages do not arrive in the order sent")
	}
	j.check(t, d, "the messages arrive in order", frame, order)

	j.run.Record.Phase("dialog")
	j.tell(t, d, "the agent asks the person", "dialog", "agy stub asks")
	j.openApp(t, d, "Agents", "1 session")
	j.see(t, d, "the session waits for the person", ui.RowShows("Agents", "Antigravity CLI", "waiting for you"))
	j.do(t, d, "open the view", key(d, "enter"), ui.WindowShows(agyTitle, "agy stub asks"))
	j.tell(t, d, "the person answers", "y", "agy stub answered: y")

	j.run.Record.Phase("restart")
	j.quit(t, d)
	again := j.display(t, bootSize)
	j.openApp(t, again, "Agents", "1 session")
	j.see(t, again, "the session stopped with Bee", ui.RowShows("Agents", "Antigravity CLI", "stopped · resumes on its next message"))
	send("after restart")
	j.see(t, again, "the message resumes it and is answered", ui.RowShows("Agents", "project · succeeded"))
	// The window is named after the session's title, its first prompt.
	j.do(t, again, "open the resumed view", key(again, "enter"), ui.WindowReads(agyTitle+" · busy", "agy stub received: [Bee message", "after restart"))
	j.quit(t, again)
}
