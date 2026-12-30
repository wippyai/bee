package ci

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
)

func write(t *testing.T, root, name, content string) {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func digest(t *testing.T, path string) string {
	t.Helper()
	sum, err := fsutil.Digest(path)
	if err != nil {
		t.Fatal(err)
	}
	return sum
}

func pins() *pyjson.Object {
	return pyjson.O("runtime", pyjson.O("module", "runtime", "version", "pin", "go", "1.27.1"))
}

func key(t *testing.T, manifest *pyjson.Object, builder string, platform *pyjson.Object) string {
	t.Helper()
	value, err := inputs(manifest, builder, platform)
	if err != nil {
		t.Fatal(err)
	}
	return contentKey(value)
}

func TestArchiveTreeUsesCachedToolsWithoutAMarkerOrGitMetadata(t *testing.T) {
	directory := t.TempDir()
	tree := filepath.Join(directory, "archive")
	platform, err := platformInputs(host)
	if err != nil {
		t.Fatal(err)
	}
	wanted := key(t, pins(), "builder", platform)
	cached := filepath.Join(directory, "cache/bee-tools", wanted)
	write(t, cached, "wippy", "cached toolchain")
	write(t, tree, "wippy.build.json", pyjson.Dump(pins(), pyjson.Format{}))
	t.Setenv("XDG_CACHE_HOME", filepath.Join(directory, "cache"))
	t.Chdir(tree)
	run := func() *pyjson.Object {
		t.Helper()
		build := toolchain{stdout: io.Discard, on: host}
		if err := build.command([]string{"--manifest", "wippy.build.json", "--builder", "builder", "--bin", ".wippy/bin"}); err != nil {
			t.Fatal(err)
		}
		record, err := readObject(".wippy/bin/bee-tools.json")
		if err != nil {
			t.Fatal(err)
		}
		return record
	}
	record := run()
	if !slices.Equal(record.Keys(), []string{"key", "inputs", "artifacts"}) || textField(record, "key") != wanted ||
		!pyjson.Equal(field(record, "artifacts"), pyjson.O("wippy", digest(t, filepath.Join(cached, "wippy")))) {
		t.Fatal(pyjson.Dump(record, pyjson.Format{}))
	}
	linked, _ := filepath.EvalSymlinks(".wippy/bin/wippy")
	wantedPath, _ := filepath.EvalSymlinks(filepath.Join(cached, "wippy"))
	if linked != wantedPath {
		t.Fatal(linked)
	}
	record.Set("source_revision", "unrelated-tool-source")
	write(t, tree, ".wippy/bin/bee-tools.json", pyjson.Dump(record, pyjson.Format{}))
	if _, stale := run().Get("source_revision"); stale {
		t.Fatal("the marker keeps a foreign member")
	}
}

func TestKeyTracksEveryToolchainPinButIgnoresApplicationPackChanges(t *testing.T) {
	manifest := pyjson.O(
		"runtime", pyjson.O("module", "runtime", "version", "abc", "go", "1.27.1", "tags", []any{"fts5"}),
		"native", []any{pyjson.O("module", "native", "version", "def", "package", "host", "factory", "New")},
		"application", pyjson.O("packs", []any{pyjson.O("sha256", "old")}))
	platform := pyjson.O("GOOS", "linux", "GOARCH", "amd64")
	original := key(t, manifest, "builder", platform)
	field(manifest, "application", "packs").([]any)[0].(*pyjson.Object).Set("sha256", "new")
	if key(t, manifest, "builder", platform) != original {
		t.Fatal("application packs change the key")
	}
	for _, change := range [][2]string{{"runtime", "version"}, {"runtime", "go"}, {"runtime", "tags"},
		{"native", "version"}, {"native", "factory"}} {
		changed := pyjson.Clone(manifest).(*pyjson.Object)
		row := field(changed, change[0])
		if change[0] == "native" {
			row = row.([]any)[0]
		}
		row.(*pyjson.Object).Set(change[1], "changed")
		if key(t, changed, "builder", platform) == original {
			t.Error("the key ignores", change)
		}
	}
	if key(t, manifest, "new-builder", platform) == original || key(t, manifest, "builder", pyjson.O("GOOS", "darwin")) == original {
		t.Error("the key ignores the builder or the platform")
	}
	if contentKey(pyjson.O("a", 1, "b", 2)) != contentKey(pyjson.O("b", 2, "a", 1)) {
		t.Error("member order changes the key")
	}
}

func TestPrebuiltImportRequiresMatchingPinsAndUntamperedArtifacts(t *testing.T) {
	source, target := t.TempDir(), t.TempDir()
	value := pyjson.O(
		"runtime", pyjson.O("module", "github.com/wippyai/runtime", "version", "pinned"),
		"native", []any{pyjson.O("module", "github.com/wippyai/bee/native", "version", "v1.2.3")},
		"builder", "builder", "platform", pyjson.O())
	for _, name := range []string{"wippy", "wippy-builder", "wippy.go.mod", "wippy.go.sum"} {
		write(t, source, name, name)
	}
	export := func(goMod string) string {
		write(t, source, "wippy.go.mod", goMod)
		provenance := pyjson.O("schema", 1, "mode", "toolchain", "manifest", value,
			"artifacts", pyjson.O("go.mod", digest(t, filepath.Join(source, "wippy.go.mod"))))
		write(t, source, "wippy.provenance.json", pyjson.Dump(provenance, pyjson.Format{}))
		os.Remove(filepath.Join(source, "bee-tools.json"))
		artifacts := pyjson.O()
		entries, err := os.ReadDir(source)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			artifacts.Set(entry.Name(), digest(t, filepath.Join(source, entry.Name())))
		}
		record := pyjson.O("key", contentKey(value), "inputs", value, "artifacts", artifacts)
		write(t, source, "bee-tools.json", pyjson.Dump(record, pyjson.Format{}))
		return contentKey(value)
	}
	wanted := export("module fixture\nrequire github.com/wippyai/runtime v1.2.3\nrequire github.com/wippyai/bee/native v1.2.3\n")
	if imported, err := importPrebuilt(source, target, value, "different-pin"); imported || err != nil {
		t.Fatal(imported, err)
	}
	if imported, err := importPrebuilt(source, target, value, wanted); !imported || err != nil {
		t.Fatal(imported, err)
	}
	write(t, source, "wippy", "stale copied binary")
	if _, err := importPrebuilt(source, target, value, wanted); err == nil || !strings.Contains(err.Error(), "artifact mismatch") {
		t.Fatal(err)
	}
	wanted = export("module fixture\n")
	if _, err := importPrebuilt(source, target, value, wanted); err == nil || !strings.Contains(err.Error(), "does not resolve all pinned modules") {
		t.Fatal(err)
	}
}

// setting is the value a command environment gives a variable.
func setting(env []string, name string) string {
	found := ""
	for _, entry := range env {
		if value, ok := strings.CutPrefix(entry, name+"="); ok {
			found = value
		}
	}
	return found
}

func TestCrossCompileTargetDoesNotChangeHostToolBinaries(t *testing.T) {
	directory := t.TempDir()
	write(t, directory, "manifest.json", pyjson.Dump(pins(), pyjson.Format{}))
	for name, value := range map[string]string{"XDG_CACHE_HOME": filepath.Join(directory, "cache"),
		"GOOS": "darwin", "GOARCH": "amd64", "CC": "clang", "CXX": "clang++"} {
		t.Setenv(name, value)
	}
	var environments [][]string
	build := toolchain{stdout: io.Discard, on: machine{"darwin", "arm64"},
		look: func(string) (string, error) { return "go", nil },
		run: func(env []string, name string, args ...string) error {
			environments = append(environments, env)
			for _, artifact := range []string{"wippy", "wippy-builder", "wippy.go.mod", "wippy.go.sum", "wippy.provenance.json"} {
				write(t, setting(env, "GOBIN"), artifact, artifact)
			}
			return nil
		}}
	if err := build.command([]string{"--manifest", filepath.Join(directory, "manifest.json"), "--builder", "builder",
		"--bin", filepath.Join(directory, "bin")}); err != nil {
		t.Fatal(err)
	}
	if len(environments) != 2 {
		t.Fatal(len(environments))
	}
	for _, env := range environments {
		for name, value := range map[string]string{"GOOS": "darwin", "GOARCH": "arm64", "CGO_ENABLED": "1", "CC": "clang", "CXX": "clang++"} {
			if setting(env, name) != value {
				t.Error(name, setting(env, name))
			}
		}
	}
}

func TestDarwinCacheIdentityUsesTheHostArchitecture(t *testing.T) {
	t.Setenv("GOOS", "linux")
	t.Setenv("GOARCH", "amd64")
	native, err := platformInputs(machine{"darwin", "arm64"})
	if err != nil || textField(native, "GOOS") != "darwin" || textField(native, "GOARCH") != "arm64" {
		t.Fatal(native, err)
	}
}
