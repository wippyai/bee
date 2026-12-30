package corpus

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
)

const repository = "../../.."

// copyTree gives a test its own corpus and generator sources.
func copyTree(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	for _, directory := range []string{"src/corpus", "drivers/src/opencode", "src/driver/opencode", "src/capability", "tests/lua/support/starter"} {
		found, err := files(repository, directory)
		if err != nil {
			t.Fatal(err)
		}
		for _, path := range found {
			data, err := os.ReadFile(filepath.Join(repository, path))
			if err != nil {
				t.Fatal(err)
			}
			target := filepath.Join(root, path)
			os.MkdirAll(filepath.Dir(target), 0o755)
			if err := os.WriteFile(target, data, 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	return root
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestGeneratedPagesAreTheCommittedOnes(t *testing.T) {
	generated, err := generate(repository)
	if err != nil {
		t.Fatal(err)
	}
	if len(generated) != 3 {
		t.Fatal(len(generated))
	}
	for _, page := range generated {
		if read(t, filepath.Join(repository, corpusDirectory, page.id+".md")) != page.content {
			t.Error("differs from the committed page:", page.id)
		}
	}
	if err := run(repository, true, io.Discard); err != nil {
		t.Error(err)
	}
}

func TestCheckReportsStalePagesAndUpdateRestoresThem(t *testing.T) {
	root := copyTree(t)
	manifest := filepath.Join(root, manifestPath)
	page := filepath.Join(root, corpusDirectory, "reference_apps/starter.md")
	wantManifest, wantPage := read(t, manifest), read(t, page)
	os.WriteFile(page, []byte("edited"), 0o644)
	var diagnostics strings.Builder
	if code := cli.Status(run(root, true, &diagnostics), io.Discard); code != 1 {
		t.Fatal(code)
	}
	want := "docs corpus is stale; run tools/corpus.py: src/corpus/reference_apps/starter.md, manifest record reference_apps/starter\n"
	if diagnostics.String() != want {
		t.Fatal(diagnostics.String())
	}
	if read(t, page) != "edited" {
		t.Fatal("check writes")
	}
	if err := run(root, false, io.Discard); err != nil {
		t.Fatal(err)
	}
	if read(t, page) != wantPage || read(t, manifest) != wantManifest {
		t.Fatal("update differs from the committed corpus")
	}
	os.Remove(page)
	os.WriteFile(manifest, []byte(strings.Replace(wantManifest, `"totals": {`, `"totals": {"bytes2": 1,`, 1)), 0o644)
	if err := run(root, false, io.Discard); err != nil || read(t, page) != wantPage {
		t.Fatal(err)
	}
}

func TestPlainScalarsResolveByYAML11(t *testing.T) {
	value, err := loadYAML([]byte("a: yes\nb: 'yes'\nc: 7\nd: 1.50\ne: ~\nf: 1e5\ng: |\n  on\n"))
	if err != nil {
		t.Fatal(err)
	}
	want := `{"a": true, "b": "yes", "c": 7, "d": 1.5, "e": null, "f": "1e5", "g": "on\n"}`
	if got := pyjson.Dump(value, pyjson.Format{}); got != want {
		t.Fatal(got)
	}
	for _, text := range []string{"a: 010", "a: 2026-01-02", "a: 0x10", "<<: {}"} {
		if _, err := loadYAML([]byte(text)); err == nil {
			t.Error("resolves", text)
		}
	}
}
