package ci

import (
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
)

var profileStages = map[string][]string{
	"strict": {"compile", "strict"}, "nonstrict": {"nonstrict"},
	"default": {"compile", "default"}, "fixtures": {"compile", "default"},
}

func seedKeys(tag string) []string {
	var found []string
	for _, stage := range []string{"compile", "strict", "nonstrict", "default"} {
		for _, name := range []string{"base", "app"} {
			found = append(found, tag+"-"+stage+"-"+name)
		}
	}
	slices.Sort(found)
	return found
}

func worktree(t *testing.T, root, baseSource string) string {
	t.Helper()
	appIndex := "version: '1.0'\nnamespace: bee\nentries:\n" +
		"- {name: base, kind: library.lua, source: 'file://base.lua'}\n" +
		"- {name: app, kind: library.lua, source: 'file://app.lua', imports: {base: 'bee:base'}}\n"
	fixtureIndex := "version: '1.0'\nnamespace: bee.tests\nentries:\n" +
		"- {name: suite, kind: library.lua, source: 'file://suite.lua', imports: {app: 'bee:app'}}\n"
	manifest := `{"application": {"module": "bee/bee", "packs": []}}`
	os.MkdirAll(filepath.Join(root, ".wippy/bin"), 0o755)
	for name, content := range map[string]string{
		".wippy.yaml": "version: '1.0'\nshutdown:\n  timeout: 3s\n", "wippy.build.json": manifest,
		"wippy.build.packed.json": manifest, "dist/bee.wapp": "wapp",
		"src/env/identity/_index.yaml": `{"version": "1.0", "namespace": "bee.env.identity", "entries": []}`,
		"src/app/base.lua":             baseSource, "src/app/app.lua": "return base.value", "src/app/_index.yaml": appIndex,
		"tests/.wippy/composition/src/app/base.lua": baseSource, "tests/.wippy/composition/src/app/app.lua": "return base.value",
		"tests/.wippy/composition/src/app/_index.yaml": appIndex,
		"tests/lua/suite.lua":                          `return "fixture"`, "tests/lua/_index.yaml": fixtureIndex,
	} {
		write(t, root, name, content)
	}
	return root
}

func appSources(t *testing.T, root string, directories []string) map[string]source {
	t.Helper()
	found, err := applicationSources(root, directories)
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func populate(t *testing.T, root, cache, tag, profile string) {
	t.Helper()
	sources := appSources(t, root, nil)
	var fixtures map[string]source
	if profile == "fixtures" {
		fixtures = appSources(t, root, []string{filepath.Join(root, "tests/.wippy/composition/src"), filepath.Join(root, "tests/lua")})
	}
	for _, stage := range profileStages[profile] {
		kind := "typecheck_fingerprint"
		if stage == "compile" {
			kind = "compile_fingerprint"
		}
		base, app := tag+"-"+stage+"-base", tag+"-"+stage+"-app"
		cacheEntry(t, cache, base, meta("entry_id", "bee:base", "source_hash", sources["bee:base"].hash, kind, base))
		cacheEntry(t, cache, app, meta("entry_id", "bee:app", "source_hash", sources["bee:app"].hash, kind, app,
			"deps", dep("base", "bee:base", kind, base)))
		if fixtures != nil {
			suite := tag + "-" + stage + "-suite"
			cacheEntry(t, cache, suite, meta("entry_id", "bee.tests:suite", "source_hash", fixtures["bee.tests:suite"].hash, kind, suite,
				"deps", dep("app", "bee:app", kind, app)))
		}
	}
}

type profileRun struct {
	name    string
	command []string
	cache   string
}

// faked is a preparer whose registry, profile checks and builder are stand-ins.
func faked(t *testing.T, root, tag, fingerprint string, seen *[]profileRun) *preparer {
	t.Helper()
	inventory := `[{"id": "bee:base", "kind": "library.lua"}, {"id": "bee:app", "kind": "library.lua"}]`
	suites := `[{"id": "bee:base", "kind": "library.lua"}, {"id": "bee:app", "kind": "library.lua"}, {"id": "bee.tests:suite", "kind": "library.lua"}]`
	p := &preparer{root: root, out: io.Discard, key: fixed(fingerprint), adapter: func() error { return nil }}
	p.output = func(dir, name string, args ...string) ([]byte, error) {
		if !slices.Equal(args, []string{"registry", "list", "--json"}) {
			return nil, fmt.Errorf("unexpected query: %v", args)
		}
		if dir == filepath.Join(root, "tests") {
			return []byte(suites), nil
		}
		return []byte(inventory), nil
	}
	p.run = func(dir string, env []string, name string, args ...string) error {
		if strings.HasSuffix(name, "bee-release-builder") {
			write(t, setting(env, "BEE_RELEASE_EXPORT"), "main.go", "package main\n")
		}
		return nil
	}
	p.check = func(name string, command []string, cores int, cache string) error {
		*seen = append(*seen, profileRun{name, command, cache})
		populate(t, root, cache, tag, name)
		return nil
	}
	return p
}

func prepareRun(t *testing.T, p *preparer, args ...string) {
	t.Helper()
	if err := p.command(args); err != nil {
		t.Fatal(err)
	}
}

func selectionsOf(t *testing.T, p *preparer) []selection {
	t.Helper()
	found, err := p.selections(false)
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func hydrate(t *testing.T, shared, stage string, selections []selection, want int) {
	t.Helper()
	got, err := hydrateCache(shared, stage, selections)
	if err != nil || got != want {
		t.Fatalf("hydrated %d, want %d: %v", got, want, err)
	}
}

func holds(found []string, wanted ...string) bool {
	return !slices.ContainsFunc(wanted, func(name string) bool { return !slices.Contains(found, name) })
}

func TestAssemblesWithTheManifestTheBuildSelected(t *testing.T) {
	t.Setenv("MANIFEST", "wippy.build.local.json")
	if manifestFile() != "wippy.build.local.json" || packedManifest() != "wippy.build.local.packed.json" {
		t.Error(manifestFile(), packedManifest())
	}
	os.Unsetenv("MANIFEST")
	if manifestFile() != "wippy.build.json" || packedManifest() != "wippy.build.packed.json" {
		t.Error(manifestFile(), packedManifest())
	}
}

func TestDivergentWorktreesIsolateReleaseStagingAndPreserveSharedCache(t *testing.T) {
	directory := t.TempDir()
	shared := filepath.Join(directory, "shared-lua-cache")
	a := worktree(t, filepath.Join(directory, "worktree-a"), `return {value = "branch-a"}`)
	b := worktree(t, filepath.Join(directory, "worktree-b"), `return {value = "branch-b"}`)
	for _, pair := range [][2]string{{a, "a"}, {b, "b"}} {
		populate(t, pair[0], shared, pair[1], "default")
		populate(t, pair[0], shared, pair[1], "fixtures")
	}
	before := cacheKeys(shared)
	t.Setenv("LUA_CACHE", shared)
	os.Unsetenv("RELEASE_LUA_CACHE")
	var seen []profileRun
	buildB := faked(t, b, "b", "fp-b", &seen)
	cacheB, baseB := buildB.caches()
	if cacheB != resolved(filepath.Join(b, ".wippy/release-lua-cache")) || baseB != resolved(shared) {
		t.Fatal(cacheB, baseB)
	}
	if got, err := hydrateCache(baseB, cacheB, selectionsOf(t, buildB)); err != nil || got == 0 {
		t.Fatal(got, err)
	}
	populate(t, b, cacheB, "b", "strict")
	populate(t, b, cacheB, "b", "nonstrict")

	// A full release prepare in worktree A, its pruning included, runs while B is mid-build.
	original := read(t, filepath.Join(a, ".wippy.yaml"))
	var seenA []profileRun
	prepareRun(t, faked(t, a, "a", "fp-a", &seenA))
	cacheA := resolved(filepath.Join(a, ".wippy/release-lua-cache"))
	for _, run := range seenA {
		if run.cache != cacheA {
			t.Fatal(run.cache)
		}
	}
	if len(seenA) == 0 || cacheA == cacheB || read(t, filepath.Join(a, ".wippy.yaml")) != original {
		t.Fatal("worktree A leaks into its configuration or B's staging")
	}

	// The default pass and assembly of B find its strict and nonstrict staging entries.
	populate(t, b, cacheB, "b", "default")
	if err := buildB.assemble(cacheB, false); err != nil {
		t.Fatal(err)
	}
	for _, pair := range [][2]string{{a, "a"}, {b, "b"}} {
		if got := cacheKeys(filepath.Join(pair[0], ".wippy/application-seed")); !slices.Equal(got, seedKeys(pair[1])) {
			t.Error(pair[1], got)
		}
	}
	if !slices.Equal(cacheKeys(shared), before) {
		t.Error("the shared cache changes")
	}
}

func TestWarmIncrementalBuildHydratesOnlyMatchingEntriesAndPrunesOnlyStaging(t *testing.T) {
	directory := t.TempDir()
	shared := filepath.Join(directory, "shared-lua-cache")
	tree := worktree(t, filepath.Join(directory, "worktree"), `return {value = "v1"}`)
	other := worktree(t, filepath.Join(directory, "other"), `return {value = "other"}`)
	populate(t, tree, shared, "v1", "default")
	populate(t, other, shared, "other", "default")
	write(t, shared, "v1/entries/not-a-dir", "ignore me")
	os.MkdirAll(filepath.Join(shared, "v1/entries/incomplete"), 0o755)
	write(t, shared, "v1/entries/corrupt/meta.json", "{bad json")

	stage := filepath.Join(tree, ".wippy/release-lua-cache")
	var seen []profileRun
	p := faked(t, tree, "v1", "fp", &seen)
	hydrate(t, shared, stage, selectionsOf(t, p), 4)
	if got := cacheKeys(stage); !slices.Equal(got, []string{"v1-compile-app", "v1-compile-base", "v1-default-app", "v1-default-base"}) {
		t.Fatal(got)
	}
	populate(t, tree, stage, "v1", "strict")
	populate(t, tree, stage, "v1", "nonstrict")

	// Only bee:app changes, so the bee:base entries stay warm across hydration and pruning.
	write(t, tree, "src/app/app.lua", `return base.value .. "!"`)
	app := appSources(t, tree, nil)["bee:app"].hash
	for _, pair := range [][2]string{{"compile", "compile_fingerprint"}, {"default", "typecheck_fingerprint"}} {
		cacheEntry(t, shared, "v2-"+pair[0]+"-app", meta("entry_id", "bee:app", "source_hash", app, pair[1], "v2-"+pair[0]+"-app",
			"deps", dep("base", "bee:base", pair[1], "v1-"+pair[0]+"-base")))
	}
	current := selectionsOf(t, p)
	hydrate(t, shared, stage, current, 2)
	if !holds(cacheKeys(stage), "v1-strict-base", "v1-nonstrict-base") {
		t.Fatal(cacheKeys(stage))
	}
	if err := retainCurrent(io.Discard, stage, current); err != nil {
		t.Fatal(err)
	}
	want := []string{"v1-compile-base", "v1-default-base", "v1-nonstrict-base", "v1-strict-base", "v2-compile-app", "v2-default-app"}
	if got := cacheKeys(stage); !slices.Equal(got, want) {
		t.Fatal(got)
	}
	if !holds(cacheKeys(shared), "v1-compile-app", "other-compile-base") {
		t.Fatal("pruning reaches the shared cache")
	}
}

func TestHydrateCacheHandlesEXDEVMissingSourceAndConcurrentVanish(t *testing.T) {
	directory := t.TempDir()
	shared, stage, stage2 := filepath.Join(directory, "shared"), filepath.Join(directory, "stage"), filepath.Join(directory, "stage2")
	tree := worktree(t, filepath.Join(directory, "wt"), "return 1")
	populate(t, tree, shared, "t", "default")
	selections := []selection{{appSources(t, tree, nil), map[string]bool{"bee:base": true, "bee:app": true}}}
	for _, pair := range [][2]string{{"", stage}, {filepath.Join(directory, "missing"), stage}, {shared, shared}} {
		hydrate(t, pair[0], pair[1], selections, 0)
	}
	linking, copying := hardLink, copyEntry
	t.Cleanup(func() { hardLink, copyEntry = linking, copying })
	hardLink = func(source, destination string) error {
		return &os.LinkError{Op: "link", Old: source, New: destination, Err: syscall.EXDEV}
	}
	hydrate(t, shared, stage, selections, 4)
	if got := cacheKeys(stage); !slices.Equal(got, []string{"t-compile-app", "t-compile-base", "t-default-app", "t-default-base"}) {
		t.Fatal(got)
	}
	hardLink = linking
	copyEntry = func(source, destination string) error {
		if filepath.Base(source) == "t-default-app" {
			return fs.ErrNotExist
		}
		return copying(source, destination)
	}
	hydrate(t, shared, stage2, selections, 3)
	leftovers := func() []string {
		found, _ := filepath.Glob(filepath.Join(stage2, "v1/entries/.hydrate-*"))
		return found
	}
	if len(leftovers()) != 0 {
		t.Fatal(leftovers())
	}
	copyEntry = copying
	os.MkdirAll(filepath.Join(stage2, "v1/entries/.hydrate-leftover"), 0o755)
	for _, cache := range []string{stage2, filepath.Join(directory, "empty-cache")} {
		if err := retainCurrent(io.Discard, cache, selections); err != nil {
			t.Fatal(err)
		}
	}
	if len(leftovers()) != 0 {
		t.Fatal(leftovers())
	}
}

func TestCIProfileExportMergeAssembleAndExportPreserved(t *testing.T) {
	directory := t.TempDir()
	restored := filepath.Join(directory, "ci-restored-lua-cache")
	tree := worktree(t, filepath.Join(directory, "ci-workspace"), `return {value = "ci"}`)
	populate(t, tree, restored, "ci", "default")
	stale := meta("entry_id", "bee:base", "source_hash", "stale", "compile_fingerprint", "stale")
	cacheEntry(t, restored, "stale-old-commit", stale)
	before := cacheKeys(restored)
	profiles := filepath.Join(tree, ".wippy/profiles")
	os.MkdirAll(profiles, 0o755)
	stage := resolved(tree) + "/.wippy/release-lua-cache"
	os.Unsetenv("RELEASE_LUA_CACHE")
	t.Setenv("LUA_CACHE", restored)
	for _, profile := range profileNames {
		var seen []profileRun
		prepareRun(t, faked(t, tree, "ci", "ci-fp", &seen), "--profile", profile, "--revision", "prepared")
		if seen[0].name != profile || seen[0].cache != stage {
			t.Fatal(seen)
		}
		if profile != "nonstrict" && !slices.Contains(seen[0].command, "LUA_CACHE="+stage) {
			t.Fatal(seen[0].command)
		}
		if profile == "fixtures" && !holds(seen[0].command, "-o", "fixture-install") {
			t.Fatal(seen[0].command)
		}
		if !slices.Equal(cacheKeys(restored), before) {
			t.Fatal("a profile changes the restored cache")
		}
		if err := os.Rename(filepath.Join(tree, ".wippy", profile+".tar"), filepath.Join(profiles, profile+".tar")); err != nil {
			t.Fatal(err)
		}
		os.RemoveAll(stage)
	}
	assembled := filepath.Join(directory, "ci-assemble-lua-cache")
	cacheEntry(t, assembled, "stale-old-commit", stale)
	t.Setenv("LUA_CACHE", assembled)
	t.Setenv("RELEASE_LUA_CACHE", assembled)
	c := quiet(tree)
	c.key = fixed("ci-fp")
	if err := c.mergeProfiles(); err != nil {
		t.Fatal(err)
	}
	var seen []profileRun
	prepareRun(t, faked(t, tree, "ci", "ci-fp", &seen), "--assemble", "--revision", "prepared")
	if len(seen) != 1 || seen[0].name != "default" || seen[0].cache != resolved(assembled) {
		t.Fatal(seen)
	}
	if got := cacheKeys(filepath.Join(tree, ".wippy/application-seed")); !slices.Equal(got, seedKeys("ci")) {
		t.Fatal(got)
	}
	kept := cacheKeys(assembled)
	if slices.Contains(kept, "stale-old-commit") || !holds(kept, "ci-default-suite", "ci-nonstrict-app") {
		t.Fatal(kept)
	}
	if err := c.export(); err != nil {
		t.Fatal(err)
	}
	found := members(t, c.prepared())
	for _, name := range []string{".wippy/lua-cache/v1/entries/ci-nonstrict-app/meta.json", ".wippy/lua-cache/v1/entries/ci-default-suite/meta.json"} {
		if _, present := found[name]; !present {
			t.Error("the export misses", name)
		}
	}
	if _, present := found[".wippy/lua-cache/v1/entries/stale-old-commit/meta.json"]; present {
		t.Error("the export carries a stale entry")
	}
}

func TestMakefileReleaseStagingIsolationAndCIContracts(t *testing.T) {
	stage := resolved(repository(t)) + "/.wippy/release-lua-cache"
	tokens := func(args ...string) []string {
		return strings.Fields(dryRun(t, append([]string{"-o", "tools"}, args...)...))
	}
	defaults := tokens("release-prepare")
	if !slices.Contains(defaults, "RELEASE_LUA_CACHE="+stage) || slices.Contains(defaults, "LUA_CACHE="+stage) {
		t.Error(defaults)
	}
	cases := []struct{ args, wanted []string }{
		{[]string{"release-prepare", "LUA_CACHE=/cache/dev"}, []string{"LUA_CACHE=/cache/dev", "RELEASE_LUA_CACHE=" + stage}},
		{[]string{"release-prepare", "RELEASE_LUA_CACHE=/cache/custom"}, []string{"RELEASE_LUA_CACHE=/cache/custom"}},
		{[]string{"ci-profile", "PROFILE=fixtures", "LUA_CACHE=/cache/restored"}, []string{"LUA_CACHE=/cache/restored", "RELEASE_LUA_CACHE=" + stage}},
		{[]string{"ci-assemble", "LUA_CACHE=/cache/ci"}, []string{"RELEASE_LUA_CACHE=/cache/ci"}},
		{[]string{"ci-stamp", "LUA_CACHE=/cache/ci"}, []string{"RELEASE_LUA_CACHE=/cache/ci"}},
	}
	for _, c := range cases {
		if found := tokens(c.args...); !holds(found, c.wanted...) {
			t.Error(c.args, found)
		}
	}
	for _, target := range []string{"lint", "test", "budgets"} {
		out := dryRun(t, "-o", "tools", target, "LUA_CACHE=/cache/dev")
		contains(t, out, "/cache/dev")
		lacks(t, out, "release-lua-cache")
	}
}
