package journeys

import (
	"encoding/json"
	"fmt"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

var bootSize = term.Size{Cols: 150, Rows: 42}

// offersInStart opens Start and checks that it offers exactly the entries.
func (j *journey) offersInStart(t *testing.T, d *bee.Display, want []string) {
	t.Helper()
	frame, err := ui.OpenStart(deadline(t), d.Terminal)
	if err == nil {
		entries, _ := ui.StartMenu(frame)
		if labels := ui.Labels(entries); !slices.Equal(labels, want) {
			err = fmt.Errorf("the Start menu offers %q, want %q", labels, want)
		}
	}
	j.check(t, d, "Start offers the stock entries", frame, err)
}

func TestBoot(t *testing.T) {
	j := start(t, "boot")

	d := j.display(t, bootSize)
	desktop := ui.TopBar(d.Screen()).Desktop
	if want := "Desktop 1 · " + filepath.Base(j.run.Project); desktop != want {
		t.Errorf("the bar names the desktop %q, want %q", desktop, want)
	}
	j.offersInStart(t, d, ui.StartEntries)
	j.do(t, d, "esc closes Start", key(d, "esc"), ui.StartClosed())
	j.see(t, d, "the empty desktop", term.HasText("No applications open · F1 Start"))
	j.do(t, d, "F1 opens Start", key(d, "f1"), ui.StartOpen())
	j.quit(t, d)

	again := j.display(t, bootSize)
	if got := ui.TopBar(again.Screen()).Desktop; got != desktop {
		t.Errorf("after a restart the bar names %q, want %q", got, desktop)
	}
	j.offersInStart(t, again, ui.StartEntries)
	j.quit(t, again)

	j.olderState(t)
	old, err := j.run.Display(bootSize)
	if err != nil {
		t.Fatal(err)
	}
	refusal := term.Where("the refusal to open older state", func(s term.Snapshot) bool {
		text := ui.Flow(s)
		return strings.Contains(text, "Bee refuses to start") && strings.Contains(text, "written by an older Bee") &&
			strings.Contains(text, "Start fresh with a new state folder or remove the old state database")
	})
	j.see(t, old, "older state is refused", refusal)
	code, err := old.Wait(deadline(t))
	if err == nil && code == 0 {
		err = fmt.Errorf("bee exits 0 after refusing the state")
	}
	j.check(t, old, "the refusal ends bee with a failure", old.Screen(), err)
}

// olderState turns the folder's state into what a Bee of the preceding state
// format left: the writer row of the migration ledger, which the product reads
// to decide, names the preceding format revision.
func (j *journey) olderState(t *testing.T) {
	t.Helper()
	database := filepath.Join(j.run.Project, ".bee", "bee.db")
	sqlite := func(statement string) string {
		cmd := exec.Command("sqlite3", "-batch", "-noheader", database, statement)
		cmd.Env = j.run.Env()
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("sqlite3: %v: %s", err, out)
		}
		return strings.TrimSpace(string(out))
	}
	const row = "FROM _migrations WHERE id = 'bee.persist:state_writer'"
	var writer map[string]any
	if err := json.Unmarshal([]byte(sqlite("SELECT description "+row)), &writer); err != nil {
		t.Fatalf("the state has no writer record: %v", err)
	}
	revision, ok := writer["format_revision"].(float64)
	if !ok || revision < 2 {
		t.Fatalf("the writer record names format revision %v", writer["format_revision"])
	}
	writer["format_revision"] = revision - 1
	raw, err := json.Marshal(writer)
	if err != nil {
		t.Fatal(err)
	}
	sqlite("UPDATE _migrations SET description = '" + strings.ReplaceAll(string(raw), "'", "''") +
		"' WHERE id = 'bee.persist:state_writer'")
}
