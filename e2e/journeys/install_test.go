package journeys

import (
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

//go:embed testdata/pantry.lua
var pantrySource string

// capability is one access an application entry asks for.
type capability struct {
	Capability string         `json:"capability"`
	Parameters map[string]any `json:"parameters,omitempty"`
	Reason     string         `json:"reason"`
}

// pantryCount is the function the pantry offers to agents.
const (
	pantryCount       = "app.pantry.app:count"
	pantryCountSource = `local function handle() return {ok = true, value = {jars = 7}} end
return {handle = handle}`
)

var (
	pantryTools    = capability{Capability: "agent.tools", Parameters: map[string]any{"tools": []string{pantryCount}}, Reason: "Count the jars"}
	pantryDatabase = capability{Capability: "app.database", Parameters: map[string]any{"name": "pantry"}, Reason: "Keep the jars you add"}
	pantryFiles    = capability{Capability: "workspace.files.read", Parameters: map[string]any{"subpath": "recipes"}, Reason: "Read the recipes folder"}
)

// pantry is the entries of an application that lists jars, adds them with A
// and deletes them with D.
func pantry(t *testing.T, capabilities ...capability) string {
	t.Helper()
	entries := []map[string]any{{
		"id": "app.pantry.app:app", "kind": "process.lua",
		"data": map[string]any{"source": pantrySource, "method": "main", "modules": []string{"tty", "process", "channel"},
			"imports": map[string]string{"client": "bee.app:client", "appearance": "bee.ui:appearance", "frame": "bee.ui:frame"}},
		"meta": map[string]any{"type": "bee.application", "application": map[string]any{
			"api_version": 1, "lifetime": "view", "revision": "1", "title": "Pantry", "instance_policy": "singleton",
			"restart_policy": "never", "menus": []string{"bee.shell:apps_menu"}, "capabilities": capabilities}},
	}}
	if slices.ContainsFunc(capabilities, func(c capability) bool { return c.Capability == pantryTools.Capability }) {
		entries = append(entries, map[string]any{
			"id": pantryCount, "kind": "function.lua",
			"data": map[string]any{"source": pantryCountSource, "method": "handle"},
			"meta": map[string]any{"type": "tool", "llm_alias": "pantry_count", "llm_description": "Count the jars of the pantry",
				"input_schema": `{"type":"object","properties":{}}`}})
	}
	raw, err := json.Marshal(entries)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

// author is a paired client that writes one overlay and asks for its delivery.
type author struct {
	j       *journey
	d       *bee.Display
	client  *bee.Client
	overlay string
	writes  int
	current float64
}

// newAuthor pairs a client and grants it the authoring tools.
func (j *journey) newAuthor(t *testing.T, d *bee.Display, overlay string) *author {
	t.Helper()
	a := &author{j: j, d: d, client: j.client(t, d, "app-author"), overlay: overlay}
	j.grant(t, d, a.client, "authoring", "Build workspace applications", "bee.mcp:authoring")
	return a
}

func (a *author) write(t *testing.T, operation string, fields map[string]any) map[string]any {
	t.Helper()
	a.writes++
	arguments := map[string]any{"operation": operation, "overlay_id": a.overlay, "expected_revision": a.current,
		"idempotency_key": a.overlay + "-" + string(rune('a'+a.writes))}
	for name, value := range fields {
		arguments[name] = value
	}
	value := a.j.call(t, a.d, a.client, "overlay", arguments)
	if revision, ok := value["revision"].(float64); ok {
		a.current = revision
	}
	return value
}

// deliver writes entries as the version and asks for its installation.
func (a *author) deliver(t *testing.T, version, entries string) map[string]any {
	t.Helper()
	if a.writes == 0 {
		a.write(t, "create", nil)
	}
	a.write(t, "put", map[string]any{"path": "entries.json", "content": entries})
	frozen := a.write(t, "freeze", nil)
	return a.j.call(t, a.d, a.client, "delivery", map[string]any{"operation": "request", "source_overlay_id": a.overlay,
		"version": version, "snapshot_digest": frozen["digest"]})
}

// tabbed holds when the bar has a window titled title.
func tabbed(title string) term.Predicate {
	return term.Where("a window tab "+title, func(s term.Snapshot) bool {
		return slices.ContainsFunc(ui.TopBar(s).Tabs, func(tab ui.Tab) bool { return tab.Title == title })
	})
}

// approveInstall approves the open request. The approved application opens by
// itself behind Needs you, and shows its window once that closes.
func (j *journey) approveInstall(t *testing.T, d *bee.Display, app string, shows ...string) {
	t.Helper()
	j.do(t, d, "approve, and "+app+" opens", key(d, "a"), tabbed(app))
	j.see(t, d, "the request is decided", ui.WindowShows("Needs you", "Approved by you"))
	j.closeWindow(t, d)
	j.see(t, d, "the window of "+app+" shows", ui.WindowShows(app, shows...))
	j.closeWindow(t, d)
}

// use opens the installed application, adds two jars and deletes one.
func (j *journey) use(t *testing.T, d *bee.Display) {
	t.Helper()
	j.openApp(t, d, "Pantry", "PANTRY LIST", "0 in stock", "The pantry is empty")
	j.do(t, d, "A adds a jar", key(d, "a"), ui.WindowShows("Pantry", "1 in stock", "jar 1"))
	j.do(t, d, "A adds another", key(d, "a"), ui.WindowShows("Pantry", "2 in stock", "jar 2"))
	j.do(t, d, "D deletes one", key(d, "d"), ui.WindowShows("Pantry", "1 in stock", "jar 1"))
	j.closeWindow(t, d)
}

// onlyAdds refuses an update card whose new access names what the installed
// version already holds.
func onlyAdds(card term.Snapshot, held string) error {
	w, ok := ui.Find(card, "Needs you")
	if !ok {
		return errors.New("Needs you is not on screen")
	}
	_, added, ok := strings.Cut(w.Prose(card), "Now also")
	added, _, _ = strings.Cut(added, "For this version")
	if !ok || strings.Contains(added, held) {
		return fmt.Errorf("the update names as added: %q", added)
	}
	return nil
}

// An application delivered through the overlay tools is installed after the
// person reads its access in Needs you, works from Start, updates with a card
// that names only what it adds, and leaves when the person removes it.
func TestInstallPath(t *testing.T) {
	j := start(t, "install-path")
	j.hive(t)
	d := j.display(t, bootSize)
	a := j.newAuthor(t, d, "pantry")
	// The folder the update asks to read.
	if err := os.MkdirAll(filepath.Join(j.run.Project, "recipes"), 0o755); err != nil {
		t.Fatal(err)
	}

	j.run.Record.Phase("install")
	a.deliver(t, "0.1.0", pantry(t, pantryDatabase))
	j.review(t, d, "Install Pantry", "Install Pantry 0.1.0", "app-author · this bee", "It can",
		"Use an isolated application database named pantry", "For this version in this workspace")
	j.approveInstall(t, d, "Pantry", "PANTRY LIST", "0 in stock")
	j.startOffers(t, d, "Pantry", true)
	j.use(t, d)

	j.run.Record.Phase("update")
	a.deliver(t, "0.2.0", pantry(t, pantryDatabase, pantryFiles))
	card := j.review(t, d, "Install Pantry", "Install Pantry 0.2.0", "Now also ◆ Read workspace files under recipes")
	j.check(t, d, "the update lists only what it adds", card, onlyAdds(card, "database"))
	j.approveInstall(t, d, "Pantry", "PANTRY LIST", "0 in stock")
	j.startOffers(t, d, "Pantry", true)

	j.run.Record.Phase("remove")
	j.openApp(t, d, "Library", "LIBRARY", "›▣ Pantry", "✓ Installed", "X Remove")
	j.do(t, d, "X asks to remove", key(d, "x"), ui.WindowReads("Library", "Remove Pantry"))
	removed := j.do(t, d, "remove", key(d, "enter"), ui.WindowShows("Library", "Pantry was removed", "1 installed"))
	var listed error
	if removed.Contains("▣ Pantry") {
		listed = errors.New("the removed application stays listed")
	}
	j.check(t, d, "the application leaves the list", removed, listed)
	// History reads the removal from its owner, which names it by its title.
	j.do(t, d, "Tab to Shared", key(d, "tab"), ui.WindowShows("Library", "SOURCE"))
	history := j.do(t, d, "Tab to History", key(d, "tab"), ui.WindowShows("Library", "Removed"))
	var named error
	if !history.Contains("▣ Pantry") || history.Contains("▣ pantry") {
		named = errors.New("History does not name the removed application by its title")
	}
	j.expect(t, "the removal is told by the application's title", history, named)
	j.closeWindow(t, d)
	j.startOffers(t, d, "Pantry", false)
	j.quit(t, d)
}
