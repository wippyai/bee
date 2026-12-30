//go:build hub

package journeys

import (
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// retype replaces the text of the field a click opens.
func (j *journey) retype(t *testing.T, d *bee.Display, action, label string, erase int, text string, want term.Predicate) {
	t.Helper()
	j.do(t, d, "edit "+action, click(d, "Library", label), ui.WindowShows("Library", "Type to edit"))
	for range erase {
		if _, err := d.Key("backspace"); err != nil {
			t.Fatal(err)
		}
	}
	if text != "" {
		if _, err := d.Type(text); err != nil {
			t.Fatal(err)
		}
	}
	j.do(t, d, action, key(d, "enter"), want)
}

// fill enters a value in the selected requirement of the package.
func (j *journey) fill(t *testing.T, d *bee.Display, value string) {
	t.Helper()
	if _, err := d.Key("enter"); err != nil {
		t.Fatal(err)
	}
	if _, err := d.Type(value); err != nil {
		t.Fatal(err)
	}
	j.do(t, d, "set "+value, key(d, "enter"), ui.WindowShows("Library", value))
}

// processes opens Processes and waits until its table lists the service or
// lists it no more.
func (j *journey) processes(t *testing.T, d *bee.Display, action, service string, running bool) {
	t.Helper()
	j.openApp(t, d, "Processes", "PROCESS", "bee.node.service:owner")
	want := term.Where(action, func(s term.Snapshot) bool {
		w, ok := ui.Find(s, "Processes")
		return ok && strings.Contains(w.Body(s), "PROCESS") && strings.Contains(w.Body(s), service) == running
	})
	j.see(t, d, action, want)
	j.closeWindow(t, d)
}

// A library from the Hub is installed through the Library after the person
// reads its authority, its service runs, and removing it stops the service.
func TestHubLibrary(t *testing.T) {
	j := start(t, "hub-library")
	d := j.display(t, bootSize)

	j.run.Record.Phase("catalogue")
	j.openApp(t, d, "Library", "1 installed")
	j.do(t, d, "Tab shows what is shared", key(d, "tab"), ui.WindowShows("Library", "Hub catalog", "Keyword bee"))
	j.do(t, d, "show developer packages", click(d, "Library", "Developer packages"), ui.WindowShows("Library", "Developer packages [x]", "◫ "))
	j.retype(t, d, "list every keyword", "Keyword bee", 3, "", ui.WindowShows("Library", "Keyword all"))
	j.retype(t, d, "search relay", "Search packages", 0, "relay", ui.WindowShows("Library", "Central Relay"))

	j.run.Record.Phase("install")
	j.do(t, d, "select Central Relay", click(d, "Library", "Central Relay"), ui.WindowShows("Library", "›◫ Central Relay"))
	j.do(t, d, "Enter opens the package", key(d, "enter"), ui.WindowShows("Library", "wippy/relay", "Review installation"))
	j.do(t, d, "review the installation", click(d, "Library", "Review installation"),
		ui.WindowShows("Library", "wippy.relay:application_host", "required"))
	j.fill(t, d, "bee:workers")
	j.do(t, d, "move to the security scope", key(d, "down", "down"), ui.WindowShows("Library", "›wippy.relay:user_security_scope"))
	j.fill(t, d, "wippy.relay.security:users")
	j.do(t, d, "P reads the authority", key(d, "p"), ui.WindowReads("Library", "BROAD AUTHORITY YOU APPROVE",
		"Can read and change Bee's registry", "Starts 1 background service by itself", "Runs in Bee's own worker group",
		"install wippy/relay", "wippy.relay:central.service"))
	j.do(t, d, "Enter asks to confirm", key(d, "enter"), ui.WindowReads("Library", "Applies once, to exactly these changes", "Enter Confirm"))
	j.do(t, d, "confirm", key(d, "enter"), ui.WindowShows("Library", "Completed: OK"))
	j.closeWindow(t, d)

	j.run.Record.Phase("running")
	j.processes(t, d, "the library's service runs", "wippy.relay:central", true)

	j.run.Record.Phase("remove")
	j.openApp(t, d, "Library", "2 installed", "›◫ wippy/relay", "X Remove")
	j.do(t, d, "X reads what removing changes", key(d, "x"), ui.WindowReads("Library", "wippy/relay", "Enter Confirm"))
	j.do(t, d, "Enter asks to confirm the removal", key(d, "enter"), ui.WindowReads("Library", "Applies once", "Enter Confirm"))
	j.do(t, d, "confirm the removal", key(d, "enter"), ui.WindowShows("Library", "Completed: OK"))
	j.closeWindow(t, d)
	j.processes(t, d, "the service is gone", "wippy.relay:central", false)
	j.quit(t, d)
}
