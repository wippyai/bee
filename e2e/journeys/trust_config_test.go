package journeys

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

const projectHooks = ".agents/hooks.json"

// writeHooks puts guard commands in the project folder's own hooks file.
func (j *journey) writeHooks(t *testing.T, commands ...string) {
	t.Helper()
	declared := make([]string, len(commands))
	for i, command := range commands {
		declared[i] = `      {"command": "` + command + `"}`
	}
	content := "{\n  \"guard\": {\n    \"PreToolUse\": [\n" + strings.Join(declared, ",\n") + "\n    ]\n  }\n}\n"
	path := filepath.Join(j.run.Project, projectHooks)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

// readCard scrolls the open request to its end and returns all it read.
func (j *journey) readCard(t *testing.T, d *bee.Display) string {
	t.Helper()
	var read strings.Builder
	frame := d.Screen()
	for range 120 {
		w, ok := ui.Find(frame, "Needs you")
		if !ok {
			j.check(t, d, "read the card", frame, errors.New("Needs you is not on screen"))
		}
		body := w.Body(frame)
		read.WriteString(body + "\n")
		if strings.Contains(body, "then press A or D") {
			return read.String()
		}
		frame = j.do(t, d, "scroll the card", key(d, "down"), term.Where("the card moves", func(s term.Snapshot) bool {
			now, ok := ui.Find(s, "Needs you")
			return ok && now.Body(s) != body
		}))
	}
	j.check(t, d, "read the card to its end", frame, errors.New("the card has no end"))
	return ""
}

func says(card string, texts ...string) error {
	for _, text := range texts {
		if !strings.Contains(card, text) {
			return fmt.Errorf("the card does not say %q", text)
		}
	}
	return nil
}

// A folder with its own agent configuration is trusted once the person has
// read that configuration; the approval lasts over restarts until it changes.
func TestFolderTrustProjectConfig(t *testing.T) {
	j := start(t, "folder-trust-config")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.writeHooks(t, "./scripts/guard-shell.sh", "./scripts/guard-write.sh")
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "coordinator")
	j.grant(t, d, client, "sessions", "Manage agent sessions", "bee.mcp:sessions")
	j.saveProfile(t, d, true)

	asks := term.HasText("1 Needs you")
	ready := ui.WindowShows(savedTitle, stub.Ready("agy"))
	trusted := ui.WindowShows(savedTitle, "folder trusted: yes", "project hooks: "+projectHooks, stub.Ready("agy"))

	j.run.Record.Phase("approve")
	frame := j.startSaved(t, d, either(asks, ready))
	if ok, _ := asks.Check(frame); !ok {
		j.check(t, d, "Bee asks to trust the folder", frame, errors.New("the agent starts without asking"))
	}
	first := j.do(t, d, "F4 opens the question", key(d, "f4"), ui.WindowReads("Needs you", "A Approve D Deny"))
	card := j.readCard(t, d)
	j.expect(t, "the card shows what the folder activates", first, says(card,
		"This folder's own agent configuration becomes active.",
		"Commands it declares run automatically",
		"File "+projectHooks+":",
		"./scripts/guard-shell.sh",
		"./scripts/guard-write.sh",
		"Scripts those commands call",
		"Until you revoke it"))
	j.approve(t, d)
	j.see(t, d, "the agent loads the project hooks", trusted)

	quiet := func(action string, frame term.Snapshot) {
		var asked error
		if ok, _ := asks.Check(frame); ok {
			asked = errors.New("the person is asked again")
		}
		j.check(t, d, action, frame, asked)
	}

	j.run.Record.Phase("reopen")
	j.quit(t, d)
	d = j.display(t, bootSize)
	j.openApp(t, d, "Agents", "1 session")
	reopened := j.do(t, d, "reopen the session", key(d, "enter"), either(asks, trusted))
	quiet("the session reopens trusted without a question", reopened)

	j.run.Record.Phase("message")
	j.quit(t, d)
	d = j.display(t, bootSize)
	j.openApp(t, d, "Agents", "1 session")
	listed := j.call(t, d, client, "session_list", map[string]any{})
	items, _ := listed["items"].([]any)
	if len(items) != 1 {
		j.check(t, d, "one session is listed", d.Screen(), fmt.Errorf("sessions %v", listed))
	}
	j.call(t, d, client, "session_send", map[string]any{"session": items[0].(map[string]any)["session"],
		"input": "after restart", "operation_key": "resume-1"})
	j.see(t, d, "the message resumes the session", ui.RowShows("Agents", "succeeded"))
	resumed := j.do(t, d, "open the resumed session", key(d, "enter"), either(asks, ui.FocusedPrints("after restart")))
	quiet("the resumed session asks nothing", resumed)
	j.see(t, d, "the resumed agent is trusted", ui.FocusedPrints("folder trusted: yes", "project hooks: "+projectHooks))
	j.closeWindow(t, d)

	j.run.Record.Phase("changed")
	// Enough commands that the card scrolls.
	commands := []string{"./scripts/guard-everything.sh"}
	for i := range 24 {
		commands = append(commands, fmt.Sprintf("./scripts/check-%02d.sh", i))
	}
	j.writeHooks(t, commands...)
	j.see(t, d, "the session list is back", ui.WindowShows("Agents", "1 session"))
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "4 profiles"))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+savedProfile))
	j.startSaved(t, d, asks)
	changed := j.do(t, d, "F4 opens the question", key(d, "f4"), ui.WindowReads("Needs you", "A Approve D Deny"))
	card = j.readCard(t, d)
	j.expect(t, "the card names the change", changed, says(card,
		"Changed since you approved this folder: "+projectHooks+" (changed)",
		"./scripts/guard-everything.sh",
		"./scripts/check-23.sh"))
	j.deny(t, d)
	j.see(t, d, "the refusal is told", term.HasText("Folder trust was not approved"))
}
