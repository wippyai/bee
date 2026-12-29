package journeys

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

const agyDefinition = "bee.driver.agy.profiles:default_window"

// openCall is the line that opens a session in a folder of the given root.
func openCall(tool, root, path, key, more string) string {
	return fmt.Sprintf(`call %s {"spec":{"definition":%q,"workdir":{"root_ref":%q,"path":%q}},%s"operation_key":%q}`,
		tool, agyDefinition, root, path, more, key)
}

// repeatedFolder refuses a refusal that names one folder more than once.
func repeatedFolder(frame term.Snapshot) error {
	w, ok := ui.Find(frame, agyTitle)
	if !ok {
		return fmt.Errorf("the window is not on screen")
	}
	_, list, ok := strings.Cut(w.Printed(frame), "agents work in on this host: ")
	list, _, _ = strings.Cut(list, ". Omit workdir")
	if !ok {
		return fmt.Errorf("the refusal names no folders")
	}
	seen := map[string]bool{}
	for _, folder := range strings.Split(list, ", ") {
		folder = strings.TrimSpace(folder)
		if seen[folder] {
			return fmt.Errorf("the refusal lists %q twice", folder)
		}
		seen[folder] = true
	}
	return nil
}

// internalFolder is a name Bee gives a folder for itself.
var internalFolder = regexp.MustCompile(`folder-[0-9a-f]{6,}`)

// inPersonTerms refuses a frame that names a folder by Bee's own name for it.
func inPersonTerms(frame term.Snapshot) error {
	if name := internalFolder.FindString(ui.Flow(frame)); name != "" {
		return fmt.Errorf("the screen names a folder %q", name)
	}
	return nil
}

// An agent opens another agent with Bee's tools and they exchange messages; a
// folder agents may not work in is refused at once, and a folder that does not
// exist fails the start where the person sees it.
func TestAgentsTalk(t *testing.T) {
	j := start(t, "agents-talk")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(j.run.Project, "team"), 0o755); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	j.startAgy(t, d)

	j.run.Record.Phase("open")
	refused := j.tell(t, d, "a folder outside is refused",
		openCall("session_open", "bee.node:machine", "etc", "outside", ""),
		"session_open failed", "FORBIDDEN", "folder /etc is not in a folder agents work in on this host")
	j.expect(t, "the refusal names each folder once", refused, repeatedFolder(refused))
	j.tell(t, d, "open a session in a folder", openCall("session_open", "bee.env:project_root", "team", "team", ""), "session_open ok")

	j.run.Record.Phase("talk")
	j.tell(t, d, "send it a message", `call session_send {"session":"$session","input":"hello from the first","operation_key":"hello"}`,
		"session_send ok")
	j.tell(t, d, "read its answer", `call session_await {"subject":"$work","timeout_ms":60000}`,
		"session_await ok", `"outcome":"succeeded"`, "agy stub received: [Bee message", "hello from the first")

	j.tell(t, d, "give it long work", `call session_send {"session":"$session","input":"busy","operation_key":"long"}`, "session_send ok")
	j.write(t, d, "await the long work", `call session_await {"subject":"$work","timeout_ms":60000}`)
	// The await answers only after the other session finishes.
	if _, err := d.Key("enter"); err != nil {
		t.Fatal(err)
	}
	j.openApp(t, d, "Agents", "2 sessions")
	j.see(t, d, "the sender waits for a reply", ui.RowShows("Agents", "Antigravity CLI", "waiting for a reply"))
	j.see(t, d, "the other session works", ui.RowShows("Agents", "Antigravity CLI", "working"))
	// The other session is listed first and has the same window title.
	j.do(t, d, "open the other session", key(d, "enter"), ui.FocusedPrints("agy stub busy"))
	j.do(t, d, "it finishes", func() (term.Mark, error) { return d.Type("done\r") }, ui.FocusedPrints("agy stub is free"))
	j.closeWindow(t, d)
	j.see(t, d, "the answer reaches the sender", ui.WindowPrints(agyTitle, "session_await ok", "agy stub is free"))

	j.run.Record.Phase("missing")
	j.tell(t, d, "start work in a missing folder", openCall("session_run", "bee.env:project_root", "nowhere", "nowhere", `"input":"hi",`),
		"session_run ok")
	failed := j.tell(t, d, "the wait returns the failure", `call session_await {"subject":"$work","timeout_ms":60000}`,
		`"code":"START_FAILED"`, `"outcome":"failed"`, "cannot resolve directory")
	j.expect(t, "the sender reads the folder's path", failed, inPersonTerms(failed))
	j.see(t, d, "the bar reports a failure", term.HasText("! Failure"))
	j.openApp(t, d, "Agents", "3 sessions")
	row := j.see(t, d, "the row shows the failure", ui.RowShows("Agents", "✗"))
	j.expect(t, "the row names the folder by its path", row, inPersonTerms(row))
	j.closeWindow(t, d)
	listed := j.do(t, d, "Recent failures lists it", choose(t, d, "Recent failures"), term.Where("the failure entry", func(s term.Snapshot) bool {
		failures, open := ui.RecentFailures(s)
		return open && failures.Count > 0 && strings.Contains(strings.Join(failures.Lines, " "), "nowhere")
	}))
	j.expect(t, "the failure names the folder by its path", listed, inPersonTerms(listed))
}
