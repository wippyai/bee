//go:build upgrade

package journeys

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// BEE_OLD names the previous release, whose state the binary under test meets.
func init() {
	if old := os.Getenv("BEE_OLD"); old != "" {
		isolation = append(isolation, bee.WithBind(bee.Bind{Env: "BEE_OLD", Source: old, Name: "bee-old"}))
	}
}

// listing is every entry under dir with its size and, for a file, its hash.
func listing(t *testing.T, dir string) map[string]string {
	t.Helper()
	found := map[string]string{}
	err := filepath.WalkDir(dir, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if !entry.Type().IsRegular() {
			found[rel] = entry.Type().String()
			return nil
		}
		file, err := os.Open(path)
		if err != nil {
			return err
		}
		defer file.Close()
		sum := sha256.New()
		size, err := io.Copy(sum, file)
		if err != nil {
			return err
		}
		found[rel] = fmt.Sprintf("%d %s", size, hex.EncodeToString(sum.Sum(nil)))
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return found
}

// changes names the entries that differ between two listings, a new folder
// once for all it holds.
func changes(before, after map[string]string) []string {
	var changed []string
	for name, was := range before {
		if now, ok := after[name]; !ok {
			changed = append(changed, "removed "+name)
		} else if now != was {
			changed = append(changed, "changed "+name)
		}
	}
	for name := range after {
		_, inNew := after[filepath.Dir(name)]
		_, parentWas := before[filepath.Dir(name)]
		if _, ok := before[name]; !ok && (!inNew || parentWas) {
			changed = append(changed, "added "+name)
		}
	}
	slices.Sort(changed)
	return changed
}

var refusedState = regexp.MustCompile(`Bee refuses to start: state in "([^"]+)" was written by an older Bee, \S+, whose state this Bee does not read\. Start fresh with a new state folder or remove the old state database\.`)

// refused starts bee in the project and checks that it shows message, exits
// with a failure and leaves the folder as it was. It returns what the message's
// first group names.
func (j *journey) refused(t *testing.T, what string, message *regexp.Regexp) string {
	t.Helper()
	before := listing(t, j.run.Project)
	d, err := j.run.Display(bootSize)
	if err != nil {
		t.Fatal(err)
	}
	var named string
	frame := j.see(t, d, what, term.Where("the refusal with its remedy", func(s term.Snapshot) bool {
		found := message.FindStringSubmatch(ui.Flow(s))
		if found == nil || !strings.HasPrefix(strings.TrimSpace(ui.Flow(s)), "bee: Bee refuses") {
			return false
		}
		named = found[len(found)-1]
		return true
	}))
	code, err := d.Wait(deadline(t))
	if err == nil && code == 0 {
		err = fmt.Errorf("bee exits 0 after refusing the state")
	}
	j.check(t, d, "the refusal ends bee with a failure", d.Screen(), err)
	var touched error
	if changed := changes(before, listing(t, j.run.Project)); len(changed) > 0 {
		touched = fmt.Errorf("refusing the folder changes it: %s", strings.Join(changed, ", "))
	}
	j.expect(t, "the refused folder is left as it was", frame, touched)
	return named
}

// A folder that the previous release left is refused with the remedy on screen,
// is left as it was, and starts clean once the person follows the remedy.
func TestUpgradeRefusal(t *testing.T) {
	old := os.Getenv("BEE_OLD")
	if old == "" {
		t.Fatal("set BEE_OLD to the previous release binary")
	}
	j := start(t, "upgrade-refusal")

	j.run.Record.Phase("previous release")
	previous, err := j.run.DisplayBinary(old, j.run.Project, bootSize)
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, previous, "the previous release shows its desktop", ui.Desktop())
	j.openApp(t, previous, "Settings", "BEE SETTINGS")
	j.quit(t, previous)
	if _, ok := listing(t, j.run.Project)[".bee/bee.db"]; !ok {
		t.Fatal("the previous release left no state database")
	}

	j.run.Record.Phase("refusal")
	folder := j.refused(t, "the state of the previous release is refused", refusedState)

	// The screen names the folder of the state and the remedy: remove the old
	// state database.
	j.run.Record.Phase("remedy")
	databases, err := filepath.Glob(filepath.Join(folder, "bee.db*"))
	if err != nil || len(databases) == 0 {
		t.Fatalf("the folder the refusal names holds no state database: %q %v", folder, err)
	}
	for _, database := range databases {
		if err := os.Remove(database); err != nil {
			t.Fatal(err)
		}
	}
	fresh := j.display(t, bootSize)
	j.openApp(t, fresh, "Agents", "SESSIONS", "No sessions yet")
	j.quit(t, fresh)

	// The state as a later release records it: the next format revision.
	j.run.Record.Phase("newer state")
	later := exec.Command("sqlite3", filepath.Join(folder, "bee.db"),
		"UPDATE _migrations SET description = json_set(description, '$.format_revision', json_extract(description, '$.format_revision') + 1) WHERE id = 'bee.persist:state_writer'")
	if out, err := later.CombinedOutput(); err != nil {
		t.Fatalf("write newer state: %v: %s", err, out)
	}
	j.refused(t, "the state of a newer release is refused", newerState)
}

var newerState = regexp.MustCompile(`Bee refuses to start: state in "[^"]+" was written by Bee \S+ \(schema format revision \d+\), which this Bee does not support\. Install Bee containing schema format revision \d+ or newer and open this folder again\.`)
