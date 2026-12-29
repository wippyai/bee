//go:build upgrade

package journeys

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"os"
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
	before := listing(t, j.run.Project)
	if _, ok := before[".bee/bee.db"]; !ok {
		t.Fatal("the previous release left no state database")
	}

	j.run.Record.Phase("refusal")
	refused, err := j.run.Display(bootSize)
	if err != nil {
		t.Fatal(err)
	}
	var folder string
	frame := j.see(t, refused, "the state of the previous release is refused", term.Where("the refusal with its remedy", func(s term.Snapshot) bool {
		found := refusedState.FindStringSubmatch(ui.Flow(s))
		if found == nil {
			return false
		}
		folder = found[1]
		return true
	}))
	code, err := refused.Wait(deadline(t))
	if err == nil && code == 0 {
		err = fmt.Errorf("bee exits 0 after refusing the state")
	}
	j.check(t, refused, "the refusal ends bee with a failure", refused.Screen(), err)
	var touched error
	if changed := changes(before, listing(t, j.run.Project)); len(changed) > 0 {
		touched = fmt.Errorf("refusing the folder changes it: %s", strings.Join(changed, ", "))
	}
	j.expect(t, "the refused folder is left as it was", frame, touched)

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
}
