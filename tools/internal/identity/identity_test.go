package identity

import (
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

const goMod = "module wippy.build/bee\n\ngo 1.27.0\n\nrequire (\n github.com/wippyai/runtime v0.1.14-0.20261007011850-2bb9e144ab06\n github.com/wippyai/bee/native v1.2.3\n)\n"

func manifest() *pyjson.Object {
	return pyjson.O(
		"runtime", pyjson.O("module", "github.com/wippyai/runtime", "version", "2bb9e144ab062548be9e5914a84f4c38cf39f797"),
		"native", []any{pyjson.O("module", "github.com/wippyai/bee/native", "version", "v1.2.3")})
}

func provenance(mod string) *pyjson.Object {
	return pyjson.O("schema", 1, "mode", "toolchain", "manifest", pyjson.Clone(manifest()),
		"artifacts", pyjson.O("go.mod", fmt.Sprintf("%x", sha256.Sum256([]byte(mod)))))
}

func nativeVersion(t *testing.T, entry *pyjson.Object) string {
	t.Helper()
	version, err := text(entry, "data", "native_version")
	if err != nil {
		t.Fatal(err)
	}
	return version
}

func TestArchiveIdentityUsesUnknownWithoutBorrowingToolOrParentRevisions(t *testing.T) {
	state, err := os.ReadFile("../../../native/host/state_format.go")
	if err != nil {
		t.Fatal(err)
	}
	directory := t.TempDir()
	tree := filepath.Join(directory, "archive")
	write := func(name, content string) {
		path := filepath.Join(tree, name)
		os.MkdirAll(filepath.Dir(path), 0o755)
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("native/host/state_format.go", string(state))
	write("wippy.build.json", pyjson.Dump(manifest(), pyjson.Format{}))
	write(".wippy/bin/wippy.provenance.json", pyjson.Dump(provenance(goMod), pyjson.Format{}))
	write(".wippy/bin/wippy.go.mod", goMod)
	write(".wippy/bin/bee-tools.json", `{"source_revision": "unrelated-tool-source"}`)
	t.Chdir(tree)
	run := func() {
		t.Helper()
		if err := Command([]string{"--version", "0.2.0-dev"}); err != nil {
			t.Fatal(err)
		}
	}
	check := func() {
		t.Helper()
		data, err := os.ReadFile("src/env/identity/_index.yaml")
		if err != nil {
			t.Fatal(err)
		}
		document, err := pyjson.Decode(data)
		if err != nil {
			t.Fatal(err)
		}
		found, _ := member(document, "entries")
		entries := found.([]any)
		revision, _ := text(entries[0], "data", "source_revision")
		source, _ := text(entries[1], "source")
		if revision != "unknown" || !strings.Contains(source, `build = "unknown"`) {
			t.Fatal(revision, source)
		}
	}
	for _, ceiling := range []string{directory, ""} {
		t.Setenv("GIT_CEILING_DIRECTORIES", ceiling)
		run()
		check()
	}
	os.Remove(".wippy/bin/bee-tools.json")
	run()
}

func TestGeneratesCompletePackIdentityFromVerifiedResolvedVersions(t *testing.T) {
	entry, err := generate(manifest(), provenance(goMod), []byte(goMod), "0.2.0-alpha.1", "revision")
	if err != nil {
		t.Fatal(err)
	}
	kind, _ := text(entry, "kind")
	meta, _ := text(entry, "meta", "type")
	data, _ := member(entry, "data")
	keys := slices.Sorted(slices.Values(data.(*pyjson.Object).Keys()))
	want := []string{"build", "native", "native_components", "native_version", "runtime", "runtime_commit",
		"source", "source_revision", "version", "website"}
	commit, _ := text(entry, "data", "runtime_commit")
	components, _ := member(entry, "data", "native_components")
	if kind != "registry.entry" || meta != "bee.binary_identity" || !slices.Equal(keys, want) ||
		commit != "v0.1.14-0.20261007011850-2bb9e144ab06" || nativeVersion(t, entry) != "v1.2.3" ||
		!pyjson.Equal(components, []any{pyjson.O("package", "github.com/wippyai/bee/native", "version", "v1.2.3")}) {
		t.Fatal(pyjson.Dump(entry, pyjson.Format{}))
	}
}

func TestAcceptsNormalizedSingleRequireDirectives(t *testing.T) {
	mod := strings.ReplaceAll(strings.ReplaceAll(goMod, "require (\n", ""), ")\n", "")
	mod = strings.ReplaceAll(mod, " github.com", "require github.com")
	entry, err := generate(manifest(), provenance(mod), []byte(mod), "0.2.0-dev", "revision")
	if err != nil || nativeVersion(t, entry) != "v1.2.3" {
		t.Fatal(err)
	}
}

func TestRefusesStalePinsAndTamperedResolutions(t *testing.T) {
	stale := provenance(goMod)
	runtime, _ := member(stale, "manifest", "runtime")
	runtime.(*pyjson.Object).Set("version", "another-commit")
	tampered := provenance(goMod)
	artifacts, _ := member(tampered, "artifacts")
	artifacts.(*pyjson.Object).Set("go.mod", strings.Repeat("0", 64))
	for _, record := range []*pyjson.Object{stale, tampered} {
		if _, err := generate(manifest(), record, []byte(goMod), "0.2.0-alpha.1", "revision"); err == nil {
			t.Error("accepted", pyjson.Dump(record, pyjson.Format{}))
		}
	}
}

func TestRefusesAVerifiedResolutionThatSelectsAnotherRuntimeCommit(t *testing.T) {
	mod := strings.ReplaceAll(goMod, "2bb9e144ab06", "aaaaaaaaaaaa")
	_, err := generate(manifest(), provenance(mod), []byte(mod), "0.2.0-dev", "revision")
	if err == nil || !strings.Contains(err.Error(), "pinned commit") {
		t.Fatal(err)
	}
}

func TestRefusesModuleReplacementsAndMissingNativeModules(t *testing.T) {
	for _, mod := range []string{goMod + "replace github.com/wippyai/bee/native => ../native\n",
		strings.ReplaceAll(goMod, " github.com/wippyai/bee/native v1.2.3\n", "")} {
		if _, err := generate(manifest(), provenance(mod), []byte(mod), "0.2.0-alpha.1", "revision"); err == nil {
			t.Error("accepted", mod)
		}
	}
}
