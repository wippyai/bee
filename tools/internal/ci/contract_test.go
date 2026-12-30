package ci

import (
	"archive/tar"
	"errors"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/composition"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

func repository(t *testing.T) string {
	t.Helper()
	root, err := filepath.Abs("../../..")
	if err != nil {
		t.Fatal(err)
	}
	return root
}

func quiet(root string) *CI {
	c := New(root)
	c.Stdout = io.Discard
	return c
}

func fixed(key string) func() (string, error) { return func() (string, error) { return key, nil } }

func dryRun(t *testing.T, args ...string) string {
	t.Helper()
	command := exec.Command("make", append([]string{"--no-print-directory", "-n"}, args...)...)
	command.Dir = repository(t)
	command.Env = slices.DeleteFunc(os.Environ(), func(entry string) bool {
		return strings.HasPrefix(entry, "MAKEFLAGS=") || strings.HasPrefix(entry, "MFLAGS=") || strings.HasPrefix(entry, "LUA_CACHE=")
	})
	out, err := command.Output()
	if err != nil {
		t.Fatal(args, err)
	}
	return string(out)
}

func contains(t *testing.T, text string, wanted ...string) {
	t.Helper()
	for _, part := range wanted {
		if !strings.Contains(text, part) {
			t.Errorf("missing %q in %.2000s", part, text)
		}
	}
}

func lacks(t *testing.T, text string, unwanted ...string) {
	t.Helper()
	for _, part := range unwanted {
		if strings.Contains(text, part) {
			t.Errorf("holds %q", part)
		}
	}
}

func initRepository(t *testing.T, root string) {
	t.Helper()
	for _, args := range [][]string{{"init", "--quiet"}, {"add", "."}} {
		command := exec.Command("git", args...)
		command.Dir = root
		if out, err := command.CombinedOutput(); err != nil {
			t.Fatalf("%s", out)
		}
	}
}

func applicationKey(t *testing.T, c *CI) string {
	t.Helper()
	key, err := c.ApplicationKey()
	if err != nil {
		t.Fatal(err)
	}
	return key
}

const emptyManifest = `{"application": {"module": "bee/bee", "packs": []}}`

func TestApplicationKeyIgnoresFixtureExecutablesAndTracksComposedSource(t *testing.T) {
	root := t.TempDir()
	for name, content := range map[string]string{"src/app.lua": "return 1", "tests/fixtures/memory/clock.lua": "return 2",
		"tests/fixtures/harness/host.yaml": "host: fixture", "tests/fixtures/harness/client.go": "package main",
		"README.md": "docs", "wippy.build.json": emptyManifest} {
		write(t, root, name, content)
	}
	initRepository(t, root)
	c := quiet(root)
	before := applicationKey(t, c)
	write(t, root, "README.md", "changed docs")
	write(t, root, "tests/fixtures/harness/client.go", "changed executable")
	if applicationKey(t, c) != before {
		t.Fatal("unused files change the key")
	}
	write(t, root, "tests/fixtures/memory/clock.lua", "return 3")
	if applicationKey(t, c) == before {
		t.Fatal("composed source leaves the key")
	}
}

func tarOf(t *testing.T, path string, members map[string]string) {
	t.Helper()
	os.MkdirAll(filepath.Dir(path), 0o755)
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	writer := tar.NewWriter(file)
	for name, content := range members {
		writer.WriteHeader(&tar.Header{Name: name, Typeflag: tar.TypeReg, Mode: 0o644, Size: int64(len(content))})
		writer.Write([]byte(content))
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestImportPreservesPreparedIdentityInCIConsumers(t *testing.T) {
	root := t.TempDir()
	c := quiet(root)
	keys := []string{"original", "imported"}
	c.key = func() (string, error) {
		next := keys[0]
		keys = keys[1:]
		return next, nil
	}
	tarOf(t, c.prepared(), map[string]string{
		"src/env/identity/_index.yaml": `{"entries": [{"name": "binary_identity", "data": {"source_revision": "prepared"}}]}`,
		".wippy/prepared.json":         `{"source_fingerprint": "original"}`})
	environment := filepath.Join(root, "environment")
	t.Setenv("GITHUB_ENV", environment)
	if err := c.importPrepared(); err != nil {
		t.Fatal(err)
	}
	if got := read(t, environment); got != "REVISION=prepared\n" {
		t.Fatal(got)
	}
	if got := read(t, c.record()); got != `{"source_fingerprint": "original", "consumer_fingerprint": "imported"}` {
		t.Fatal(got)
	}
}

func TestExtractionStaysInsideTheDestination(t *testing.T) {
	for _, name := range []string{"../escape", "a/../../escape"} {
		directory := t.TempDir()
		tarOf(t, filepath.Join(directory, "a.tar"), map[string]string{name: "x"})
		target := filepath.Join(directory, "target")
		os.Mkdir(target, 0o755)
		if extract(filepath.Join(directory, "a.tar"), target) == nil {
			t.Error(name, "extracts")
		}
		if _, err := os.Stat(filepath.Join(directory, "escape")); err == nil {
			t.Fatal(name, "leaves the destination")
		}
	}
}

func TestArchiveKeepsTreesModesAndLinks(t *testing.T) {
	root := t.TempDir()
	write(t, root, "tree/a", "content")
	os.Chmod(filepath.Join(root, "tree/a"), 0o755)
	os.Link(filepath.Join(root, "tree/a"), filepath.Join(root, "tree/b"))
	os.Symlink("a", filepath.Join(root, "tree/c"))
	archived := filepath.Join(root, "a.tar")
	if err := writeArchive(archived, "tree/skipped", func(a *archive) error { return a.add(filepath.Join(root, "tree"), "tree") }); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(root, "target")
	os.Mkdir(target, 0o755)
	if err := extract(archived, target); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"tree/a", "tree/b", "tree/c"} {
		info, err := os.Stat(filepath.Join(target, name))
		if err != nil || info.Mode().Perm() != 0o755 || read(t, filepath.Join(target, name)) != "content" {
			t.Fatal(name, info, err)
		}
	}
	if link, err := os.Readlink(filepath.Join(target, "tree/c")); err != nil || link != "a" {
		t.Fatal(link, err)
	}
}

func TestCITestsComposeWithoutLintAndLocalTargetsStillCheckFixtures(t *testing.T) {
	local := dryRun(t, "test-shard", "SHARD=1", "CI_TESTS=")
	contains(t, local, "beetool compose", "wippy lint", "go test -count=1")
	remote := dryRun(t, "test-shard", "SHARD=1", "CI_TESTS=1", "TEST_CACHE_MODE=readonly")
	contains(t, remote, "beetool compose", "wippy install", "--lua-cache-mode readonly")
	lacks(t, remote, "go test", "wippy lint", "verify-prepared")
	lint := jobs(t, "ci.yml")["lint"]
	if run := stepNamed(t, lint, "Hygiene, corpus and tooling tests")["run"]; run != "make ci-lint" {
		t.Fatal(run)
	}
}

func TestDriversModuleSuitesRunInTheirOwnHarnessWithTheFullSuite(t *testing.T) {
	harness := filepath.Join(repository(t), "drivers/test")
	contains(t, dryRun(t, "test-drivers"), "cd "+harness+" && ", "wippy install", "wippy lint", "env -i ", "wippy test", "No tests found")
	full := dryRun(t, "test")
	contains(t, full, "cd "+harness+" && ", "beetest run")
}

func TestProfileMergeRejectsOtherSourcesAndMissingChecks(t *testing.T) {
	root := t.TempDir()
	c := quiet(root)
	c.key = fixed("current")
	for _, name := range profileNames {
		fingerprint := "current"
		if name == "fixtures" {
			fingerprint = "old"
		}
		tarOf(t, filepath.Join(root, ".wippy/profiles", name+".tar"), map[string]string{
			".wippy/profile.json": `{"profile": "` + name + `", "source_fingerprint": "` + fingerprint + `"}`})
	}
	if err := c.mergeProfiles(); err == nil || !strings.Contains(err.Error(), "fixtures") {
		t.Fatal(err)
	}
	os.Remove(filepath.Join(root, ".wippy/profiles/fixtures.tar"))
	if err := c.mergeProfiles(); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
}

func meta(members ...any) *pyjson.Object { return pyjson.O(members...) }

func dep(alias, id, stage, value string) []any {
	return []any{pyjson.O("alias", alias, "id", id, stage, value)}
}

func keys[T any](values map[string]T) []string {
	var found []string
	for name := range values {
		found = append(found, name)
	}
	slices.Sort(found)
	return found
}

func TestSeedKeepsUnchangedEntriesAndInvalidatesChangedDependencyClosures(t *testing.T) {
	entries := map[string]*pyjson.Object{
		"compile-a": meta("entry_id", "bee:a", "source_hash", "current", "compile_fingerprint", "a"),
		"old-a":     meta("entry_id", "bee:a", "source_hash", "old", "compile_fingerprint", "old"),
		"compile-b": meta("entry_id", "bee:b", "source_hash", "b", "compile_fingerprint", "b",
			"deps", dep("a", "bee:a", "compile_fingerprint", "a")),
		"old-b": meta("entry_id", "bee:b", "source_hash", "b", "compile_fingerprint", "old-b",
			"deps", dep("a", "bee:a", "compile_fingerprint", "old")),
		"fixture": meta("entry_id", "bee.tests:a", "source_hash", "fixture", "compile_fingerprint", "fixture"),
	}
	chosen := selection{map[string]source{"bee:a": {"current", map[string]string{}}, "bee:b": {"b", map[string]string{"a": "bee:a"}}},
		map[string]bool{"bee:a": true, "bee:b": true}}
	if got := keys(selectEntries(entries, chosen)); !slices.Equal(got, []string{"compile-a", "compile-b"}) {
		t.Fatal(got)
	}
	chosen.sources["bee:b"] = source{"b", map[string]string{"renamed": "bee:a"}}
	if got := keys(selectEntries(entries, chosen)); !slices.Equal(got, []string{"compile-a"}) {
		t.Fatal(got)
	}
}

func TestSelectionResolvesInstalledModulesSeparatelyFromFixtureSources(t *testing.T) {
	root := t.TempDir()
	write(t, root, "drivers/src/bounds.lua", `return "edited driver"`)
	write(t, root, "drivers/src/_index.yaml", "namespace: bee.drivers.values\nentries:\n- name: bounds\n  kind: library.lua\n  source: file://bounds.lua\n")
	installed := pyjson.O("kind", "library.lua", "source", `return "published driver"`,
		"imports", pyjson.O("clock", "bee.drivers.values:clock"), "modules", []any{"time"}, "method", "ignored_for_libraries")
	var queries [][]string
	p := &preparer{root: root, out: io.Discard, output: func(dir, name string, args ...string) ([]byte, error) {
		queries = append(queries, args)
		if dir != root {
			t.Error(dir)
		}
		if args[1] == "list" {
			return []byte(`[{"id": "bee.drivers.values:bounds", "kind": "library.lua"}]`), nil
		}
		if !slices.Equal(args[1:], []string{"show", "bee.drivers.values:bounds", "--json"}) {
			t.Error(args)
		}
		return []byte(pyjson.Dump(pyjson.O("kind", "library.lua", "data", installed), pyjson.Format{})), nil
	}}
	published, err := p.selection(root, nil)
	if err != nil {
		t.Fatal(err)
	}
	want, err := sourceMetadata(installed, "")
	if err != nil {
		t.Fatal(err)
	}
	got := published.sources["bee.drivers.values:bounds"]
	if len(queries) != 2 || !slices.Equal(keys(published.ids), []string{"bee.drivers.values:bounds"}) || got.hash != want.hash ||
		len(got.imports) != 2 || got.imports["clock"] != "bee.drivers.values:clock" || got.imports["time"] != ":time" {
		t.Fatal(queries, got)
	}
	queries = nil
	fixtures, err := p.selection(root, []string{filepath.Join(root, "drivers/src")})
	if err != nil || len(queries) != 1 || fixtures.sources["bee.drivers.values:bounds"].hash == got.hash {
		t.Fatal(queries, err)
	}
}

func cacheEntry(t *testing.T, cache, name string, value *pyjson.Object) {
	t.Helper()
	write(t, cache, "v1/entries/"+name+"/meta.json", pyjson.Dump(value, pyjson.Format{}))
	write(t, cache, "v1/entries/"+name+"/payload", "cached")
}

func cacheKeys(cache string) []string {
	var found []string
	entries, _ := os.ReadDir(filepath.Join(cache, "v1/entries"))
	for _, entry := range entries {
		if entry.IsDir() {
			found = append(found, entry.Name())
		}
	}
	return found
}

func TestSeedExportExcludesOtherModuleVersionsAndTheirTransitiveDependents(t *testing.T) {
	entries := map[string]*pyjson.Object{}
	for _, version := range []string{"published", "edited"} {
		for _, stage := range []string{"compile", "typecheck"} {
			fingerprint := stage + "_fingerprint"
			entries[version+"-"+stage] = meta("entry_id", "drivers:bounds", "source_hash", version, fingerprint, version+stage)
			entries[version+"-consumer-"+stage] = meta("entry_id", "bee:consumer", "source_hash", "unchanged",
				fingerprint, version+"consumer"+stage, "deps", dep("bounds", "drivers:bounds", fingerprint, version+stage))
			entries[version+"-outer-"+stage] = meta("entry_id", "bee:outer", "source_hash", "outer",
				fingerprint, version+"outer"+stage, "deps", dep("consumer", "bee:consumer", fingerprint, version+"consumer"+stage))
		}
	}
	entries["unknown"] = meta("entry_id", "other:unknown", "source_hash", "unverified", "compile_fingerprint", "unknown")
	sources := map[string]source{
		"drivers:bounds": {"published", map[string]string{}},
		"bee:consumer":   {"unchanged", map[string]string{"bounds": "drivers:bounds"}},
		"bee:outer":      {"outer", map[string]string{"consumer": "bee:consumer"}}}
	ids := map[string]bool{}
	for _, entry := range entries {
		ids[textField(entry, "entry_id")] = true
	}
	var expected, known []string
	for _, name := range keys(entries) {
		if strings.HasPrefix(name, "published-") {
			expected = append(expected, name)
		}
		if name != "unknown" {
			known = append(known, name)
		}
	}
	chosen := selection{sources, ids}
	if got := keys(selectEntries(entries, chosen)); !slices.Equal(got, expected) {
		t.Fatal(got)
	}
	root := t.TempDir()
	cache := filepath.Join(root, "cache")
	for name, value := range entries {
		cacheEntry(t, cache, name, value)
	}
	if err := exportSeed(io.Discard, cache, filepath.Join(root, "seed"), chosen); err != nil {
		t.Fatal(err)
	}
	if got := cacheKeys(filepath.Join(root, "seed")); !slices.Equal(got, expected) {
		t.Fatal(got)
	}
	edited := map[string]source{}
	for name, value := range sources {
		edited[name] = value
	}
	edited["drivers:bounds"] = source{"edited", map[string]string{}}
	if err := retainCurrent(io.Discard, cache, []selection{chosen, {edited, ids}}); err != nil {
		t.Fatal(err)
	}
	if got := cacheKeys(cache); !slices.Equal(got, known) {
		t.Fatal(got)
	}
}

func members(t *testing.T, path string) map[string]string {
	t.Helper()
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	found := map[string]string{}
	reader := tar.NewReader(file)
	for {
		header, err := reader.Next()
		if err == io.EOF {
			return found
		}
		if err != nil {
			t.Fatal(err)
		}
		content, _ := io.ReadAll(reader)
		found[header.Name] = string(content)
	}
}

func TestExportCarriesGeneratedFixtureSources(t *testing.T) {
	root := t.TempDir()
	names := []string{"tests/lua/threads/recovery.lua", "tests/lua/threads/recovery_worker.lua", "tests/lua/harness/host/_index.yaml"}
	for _, name := range names {
		write(t, root, name, "generated fixture")
	}
	c := quiet(root)
	t.Setenv("LUA_CACHE", filepath.Join(root, "absent"))
	if err := c.export(); err != nil {
		t.Fatal(err)
	}
	found := members(t, c.prepared())
	for _, name := range names {
		if found[name] != "generated fixture" {
			t.Error(name, found[name])
		}
	}
}

func TestApplicationKeyTracksContentWithoutCommitMetadata(t *testing.T) {
	root := t.TempDir()
	write(t, root, "src/app.lua", "return 1")
	manifest := `{"application": {"module": "bee/bee", "packs": [{"module": "bee/bee", "sha256": "old"}, {"module": "wippy/test", "sha256": "pinned"}]}}`
	write(t, root, "wippy.build.json", manifest)
	c := quiet(root)
	c.Run = func(name string, args ...string) (string, error) {
		if slices.Contains(args, "rev-parse") {
			t.Error("the key reads commit metadata")
		}
		return "src/app.lua", nil
	}
	before := applicationKey(t, c)
	if applicationKey(t, c) != before {
		t.Fatal("unstable key")
	}
	write(t, root, "wippy.build.json", strings.ReplaceAll(manifest, "old", "generated"))
	if applicationKey(t, c) != before {
		t.Fatal("the application pack digest changes the key")
	}
	write(t, root, "wippy.build.json", strings.ReplaceAll(manifest, "pinned", "changed"))
	if applicationKey(t, c) == before {
		t.Fatal("a pinned pack leaves the key")
	}
	write(t, root, "src/app.lua", "return 2")
	if applicationKey(t, c) == before {
		t.Fatal("source leaves the key")
	}
}

func TestBuilderPinUsesMakeAndHonorsOverride(t *testing.T) {
	t.Setenv("BUILDER_VERSION", "reviewed-pin")
	pin, err := quiet(repository(t)).Run("make", "--no-print-directory", "builder-version")
	if err != nil || pin != "reviewed-pin" {
		t.Fatal(pin, err)
	}
}

func replies(t *testing.T, c *CI, values ...string) *[]string {
	t.Helper()
	calls := &[]string{}
	c.Run = func(name string, args ...string) (string, error) {
		*calls = append(*calls, args[len(args)-1])
		next := values[0]
		values = values[1:]
		return next, nil
	}
	return calls
}

func TestReleaseAcceptsOnlySuccessfulCIAtExactSHAAndRetainedArtifact(t *testing.T) {
	sha := strings.Repeat("a", 40)
	output := filepath.Join(t.TempDir(), "output")
	t.Setenv("GITHUB_REPOSITORY", "wippyai/bee")
	t.Setenv("GITHUB_OUTPUT", output)
	os.Unsetenv("CI_PROOF_BRANCH")
	run := func(changes ...string) string {
		candidate := pyjson.O("id", 12, "head_sha", sha, "head_branch", "main", "event", "push", "conclusion", "success")
		if len(changes) == 2 {
			candidate.Set(changes[0], changes[1])
		}
		return pyjson.Dump(pyjson.O("workflow_runs", []any{candidate}), pyjson.Format{})
	}
	for _, changes := range [][]string{{"head_sha", strings.Repeat("b", 40)}, {"head_branch", "feature/example"},
		{"conclusion", "failure"}, {"event", "pull_request"}} {
		c := quiet(t.TempDir())
		replies(t, c, sha, run(changes...))
		if err := c.requireCI(); err == nil || !strings.Contains(err.Error(), "exact SHA") {
			t.Error(changes, err)
		}
	}
	for _, expired := range []bool{true, false} {
		artifacts := pyjson.Dump(pyjson.O("artifacts", []any{pyjson.O("name", "bee-application-fingerprint", "expired", expired)}), pyjson.Format{})
		c := quiet(t.TempDir())
		c.key = fixed("fingerprint")
		calls := replies(t, c, sha, run(), artifacts)
		err := c.requireCI()
		if expired {
			if err == nil || !strings.Contains(err.Error(), "retained prepared") {
				t.Fatal(err)
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		listing := (*calls)[1]
		contains(t, listing, "head_sha="+sha)
		lacks(t, listing, "status=")
		if got := read(t, output); got != "run-id=12\nartifact=bee-application-fingerprint\n" {
			t.Fatal(got)
		}
	}
}

func outputs(t *testing.T, c *CI, release, buildHost string) []output {
	t.Helper()
	found, err := c.ToolsOutputs(release, buildHost)
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func TestContentKeysCoverApplicationAndToolchainInputs(t *testing.T) {
	c := quiet(repository(t))
	first := applicationKey(t, c)
	underlying := c.Run
	var listed []string
	c.Run = func(name string, args ...string) (string, error) {
		if listed == nil {
			listed = args
		}
		return underlying(name, args...)
	}
	if applicationKey(t, c) != first || !slices.Contains(listed, "src") || !slices.Contains(listed, "tests/lua") {
		t.Fatal(listed)
	}
	linux := outputs(t, c, "linux/amd64", "")
	if value(linux, "cache-key") == value(outputs(t, c, "linux/arm64", ""), "cache-key") {
		t.Error("targets share a cache key")
	}
	toolsKey, err := underlying("make", "--no-print-directory", "tools-key")
	if err != nil || value(linux, "tools-key") != toolsKey {
		t.Error(toolsKey, err)
	}
}

func TestMacOSCacheKeysMatchForBothTargetsAndTagVersions(t *testing.T) {
	c := quiet(repository(t))
	t.Setenv("GITHUB_REF", "refs/heads/main")
	t.Setenv("BEE_VERSION", "v0.2.0-dev")
	expected := value(outputs(t, c, "darwin/arm64", "darwin/arm64"), "cache-key")
	t.Setenv("GITHUB_REF", "refs/tags/v0.2.1-alpha.7")
	t.Setenv("BEE_VERSION", "v0.2.1-alpha.7")
	for _, release := range []string{"darwin/amd64", "darwin/arm64"} {
		if got := value(outputs(t, c, release, "darwin/arm64"), "cache-key"); got != expected {
			t.Error(release, got, expected)
		}
	}
}

type object = *pyjson.Object

func document(t *testing.T, path string) object {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(repository(t), path))
	if err != nil {
		t.Fatal(err)
	}
	value, err := yamlload.Load(data)
	if err != nil {
		t.Fatal(err)
	}
	return value.(object)
}

func jobs(t *testing.T, workflow string) map[string]object {
	t.Helper()
	found := map[string]object{}
	declared := field(document(t, ".github/workflows/"+workflow), "jobs").(object)
	for _, name := range declared.Keys() {
		found[name] = field(declared, name).(object)
	}
	return found
}

func steps(job object) []object {
	var found []object
	list, _ := field(job, "steps").([]any)
	for _, step := range list {
		found = append(found, step.(object))
	}
	return found
}

func text(step object, name string) string { return textField(step, name) }

func stepNamed(t *testing.T, job object, name string) map[string]string {
	t.Helper()
	for _, step := range steps(job) {
		if text(step, "name") == name {
			return map[string]string{"run": text(step, "run")}
		}
	}
	t.Fatal("no step named", name)
	return nil
}

func using(list []object, action string) []object {
	var found []object
	for _, step := range list {
		if strings.Contains(text(step, "uses"), action) {
			found = append(found, step)
		}
	}
	return found
}

func commandsOf(job object) []string {
	var found []string
	for _, step := range steps(job) {
		if run := text(step, "run"); run != "" {
			found = append(found, run)
		}
	}
	return found
}

func TestPreparationIsSharedAndReleaseNeverSavesCachesOrRunsTests(t *testing.T) {
	var action []object
	for _, step := range field(document(t, ".github/actions/setup-bee/action.yml"), "runs", "steps").([]any) {
		action = append(action, step.(object))
	}
	caches := using(action, "actions/cache")
	if len(caches) != 3 || len(using(caches, "/restore@")) != 3 {
		t.Fatal("the setup action restores three caches")
	}
	if _, fallback := field(caches[0], "with").(object).Get("restore-keys"); fallback ||
		textField(caches[1], "with", "restore-keys") != "${{ steps.key.outputs.cache-prefix }}" ||
		textField(caches[1], "with", "path") != "${{ steps.key.outputs.go-path }}" {
		t.Error("cache restore settings")
	}
	golang := using(action, "actions/setup-go@")
	if len(golang) != 1 || field(golang[0], "with", "cache") != false || textField(golang[0], "with", "go-version-file") != "tools/go.mod" {
		t.Error("setup-go")
	}
	if len(using(action, "actions/setup-python@")) != 0 {
		t.Error("the action sets up Python")
	}
	if !slices.ContainsFunc(action, func(step object) bool { return text(step, "run") == "make tools" }) {
		t.Error("the action builds the tools")
	}
	release := jobs(t, "release.yml")
	if !slices.Equal(keys(release), []string{"build", "prepare", "release"}) {
		t.Fatal(keys(release))
	}
	for _, job := range release {
		for _, step := range steps(job) {
			lacks(t, text(step, "uses"), "/save@")
			lacks(t, text(step, "run"), "make lint", "make boot-check", "make test")
		}
	}
	prepare := steps(release["prepare"])
	contains(t, text(prepare[2], "run"), "make ci-require")
	if got := textField(prepare[2], "env", "CI_PROOF_BRANCH"); got != "${{ github.event_name == 'workflow_dispatch' && inputs.dry_run && github.ref_name || 'main' }}" {
		t.Error(got)
	}
	ci := jobs(t, "ci.yml")
	// These jobs run the tooling before the Bee setup action.
	for _, job := range []object{release["prepare"], ci["check"], ci["plan"]} {
		list := steps(job)
		if len(using(list[1:2], "actions/setup-go@")) != 1 {
			t.Error("a job runs the tooling without Go")
		}
	}
	profiles := ci["profiles"]
	if textField(ci["prepare"], "needs") != "profiles" {
		t.Error("prepare needs the profiles")
	}
	if _, needs := profiles.Get("needs"); needs ||
		!pyjson.Equal(field(profiles, "strategy", "matrix", "profile"), []any{"strict", "nonstrict", "fixtures"}) {
		t.Error("profile matrix")
	}
	var saves []object
	for _, job := range ci {
		for _, step := range using(steps(job), "actions/cache/save@") {
			if strings.Contains(text(step, "name"), "Lua") {
				saves = append(saves, step)
			}
		}
	}
	if len(saves) != 1 || textField(saves[0], "with", "key") != "${{ steps.setup.outputs.lua-cache-key }}" {
		t.Error("one Lua cache save")
	}
	for _, name := range []string{"lint", "boot", "tests"} {
		job := ci[name]
		if _, needs := job.Get("needs"); needs || text(job, "runs-on") != "ubuntu-24.04" || len(using(steps(job), "actions/download-artifact@")) != 0 {
			t.Error(name)
		}
		if name != "lint" && (textField(job, "env", "TEST_CACHE_MODE") != "readonly" || textField(job, "env", "CI_TESTS") != "1") {
			t.Error(name, "environment")
		}
	}
	needs := field(ci["check"], "needs").([]any)
	if !slices.Contains(needs, any("profiles")) || !slices.Contains(needs, any("drivers")) {
		t.Error(needs)
	}
	if _, needs := ci["drivers"].Get("needs"); needs || !slices.Equal(commandsOf(ci["drivers"]), []string{"make test-drivers"}) {
		t.Error("drivers job")
	}
	var darwin []string
	for _, row := range field(release["build"], "strategy", "matrix", "include").([]any) {
		if textField(row, "goos") == "darwin" {
			darwin = append(darwin, textField(row, "goarch"))
		}
	}
	slices.Sort(darwin)
	if !slices.Equal(darwin, []string{"amd64", "arm64"}) {
		t.Error(darwin)
	}
	commands := dryRun(t, "release-compile")
	lacks(t, commands, "process-guard", "beetest", "go test", "flock ")
	contains(t, commands, "bee-release-builder build", "beetool release-builder", "beetool verify-target")
}

func TestGateRejectsSkippedCancelledAndFailedChecks(t *testing.T) {
	c := quiet(t.TempDir())
	for _, status := range []string{"failure", "cancelled", "skipped"} {
		t.Setenv("CHECK_RESULTS", `{"lint": {"result": "`+status+`"}}`)
		if c.gate() == nil {
			t.Error(status, "passes the gate")
		}
	}
	t.Setenv("CHECK_RESULTS", `{"lint": {"result": "success"}, "warm": {"result": "skipped"}}`)
	t.Setenv("WARM_REQUIRED", "false")
	if err := c.gate(); err != nil {
		t.Error(err)
	}
}

func TestDevelopmentVersionsOutrankLegacyHubReleaseLine(t *testing.T) {
	if got := textField(document(t, "wippy.yaml"), "version"); got != "0.2.0-dev" {
		t.Error(got)
	}
	contains(t, read(t, filepath.Join(repository(t), "Makefile")), "VERSION ?= 0.2.0-dev")
	manifest, err := quiet(repository(t)).manifest()
	if err != nil {
		t.Fatal(err)
	}
	for _, pack := range field(manifest, "application", "packs").([]any) {
		if textField(pack, "module") == "bee/bee" {
			if got := textField(pack, "version"); got != "0.2.0-dev" {
				t.Error(got)
			}
			return
		}
	}
	t.Error("no bee/bee pack")
}

func TestThePackPublishesTheRegistryConfigurationTheRepositoryBootsWith(t *testing.T) {
	if _, present := document(t, ".wippy.yaml").Get("registry"); !present {
		t.Error("no registry configuration")
	}
	sections, _ := field(document(t, "wippy.yaml"), "publish", "runtime", "sections").([]any)
	if !slices.Contains(sections, any("registry")) {
		t.Error(sections)
	}
}

func TestTheApplicationKeyCoversWhatComposeReads(t *testing.T) {
	root := repository(t)
	c := quiet(root)
	covered, err := c.applicationFiles()
	if err != nil {
		t.Fatal(err)
	}
	listing, err := c.Run("git", append([]string{"ls-files", "--"}, composition.Sources()...)...)
	if err != nil {
		t.Fatal(err)
	}
	composed := splitLines(listing)
	if !slices.ContainsFunc(composed, func(name string) bool { return strings.HasPrefix(name, "drivers/src/") }) {
		t.Fatal("the composition holds no driver source")
	}
	for _, name := range composed {
		if !slices.Contains(covered, name) {
			t.Error("the key misses", name)
		}
	}
	// Composing a tree of covered files alone shows that compose reads no other.
	only := t.TempDir()
	for _, name := range covered {
		write(t, only, name, read(t, filepath.Join(root, name)))
	}
	if err := composition.Compose(only); err != nil {
		t.Fatal(err)
	}
	host := read(t, filepath.Join(only, "tests/.wippy/composition/src/harness/host/_index.yaml"))
	contains(t, host, filepath.Join(only, "tests/fixtures/harness/bin/claude"), "state_dir: "+filepath.Join(only, "tests/.wippy"))
}

func TestWorkflowPackagesExactBytesAndRefusesPlatformPackDrift(t *testing.T) {
	release := jobs(t, "release.yml")
	contains(t, stepNamed(t, release["build"], "Package with checksum")["run"], "make release-package")
	if verify := stepNamed(t, release["release"], "Verify every binary embeds the release pack")["run"]; verify != "make release-verify" {
		t.Fatal(verify)
	}
	folder := t.TempDir()
	write(t, folder, "dist/bee", "fixture binary")
	write(t, folder, "dist/bee.wapp", "fixture embedded pack")
	write(t, folder, ".wippy/bin/wippy-builder", "#!/bin/sh\ncp \"$2\" \"$4\"\n")
	os.Chmod(filepath.Join(folder, ".wippy/bin/wippy-builder"), 0o755)
	c := quiet(folder)
	for _, platform := range []string{"linux/amd64", "linux/arm64", "darwin/amd64", "darwin/arm64"} {
		if err := c.Package(platform, "0.2.0-alpha.1"); err != nil {
			t.Fatal(err)
		}
	}
	if got := read(t, filepath.Join(folder, "dist/bee-0.2.0-alpha.1.wapp")); got != "fixture embedded pack" {
		t.Fatal(got)
	}
	if err := c.VerifyRelease(); err != nil {
		t.Fatal(err)
	}
	write(t, folder, "dist/bee-darwin-arm64.wapp.sha256", strings.Repeat("0", 64)+"  bee-0.2.0-alpha.1.wapp\n")
	if err := c.VerifyRelease(); err == nil || !strings.Contains(err.Error(), "checksum mismatch") {
		t.Fatal(err)
	}
}

func TestReleaseUploadsAndPublishesTheEmbeddedPack(t *testing.T) {
	release := jobs(t, "release.yml")
	uploads := using(steps(release["build"]), "actions/upload-artifact@")
	if !slices.ContainsFunc(uploads, func(step object) bool { return strings.Contains(textField(step, "with", "path"), ".wapp") }) {
		t.Error("the build uploads no pack")
	}
	contains(t, stepNamed(t, release["release"], "Create the release")["run"], "make release-publish")
	if !slices.Contains(commandsOf(release["release"]), "make release-verify") {
		t.Error("the release is not verified")
	}
	contains(t, read(t, filepath.Join(repository(t), "Makefile")), "hub-publish:")
}

func TestAllStagesRunSeriallyWithTheFullSuiteAndAFailedStageFailsTheGate(t *testing.T) {
	check := func(stages string) (string, error) {
		command := exec.Command("make", "--no-print-directory", "check", "MAKE="+stages, "TESTS=ignored")
		command.Dir = repository(t)
		out, err := command.Output()
		return string(out), err
	}
	out, err := check("echo")
	lines := splitLines(strings.TrimRight(out, "\n"))
	if err != nil || lines[len(lines)-1] != "--no-print-directory -j1 lint fixture-lint boot-check test TESTS=" {
		t.Fatal(out, err)
	}
	if _, err := check("false"); err == nil {
		t.Fatal("a failed stage passes")
	}
}

func splitLines(text string) []string { return strings.Split(text, "\n") }

func TestAFailedLocalManifestFailsMake(t *testing.T) {
	command := exec.Command("make", "--no-print-directory", "-n", "builder-version",
		"RUNTIME_SOURCE="+filepath.Join(t.TempDir(), "absent"))
	command.Dir = repository(t)
	out, err := command.CombinedOutput()
	if err == nil || !strings.Contains(string(out), "local build manifest") {
		t.Fatalf("make continues over a failed local manifest: %v\n%s", err, out)
	}
}
