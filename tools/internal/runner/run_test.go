package runner

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// named builds a selection of entries in the given order.
func named(suite string, names ...string) *entrySet {
	set := newEntrySet()
	for _, name := range names {
		set.add(name, entry{suite: suite})
	}
	return set
}

func equalGroups(a [][]string, b ...[]string) bool { return slices.EqualFunc(a, b, slices.Equal) }

func write(t *testing.T, path, content string) {
	t.Helper()
	os.MkdirAll(filepath.Dir(path), 0o755)
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestShardPassesOnlyItsSelectedEntriesAsWippyTestFilters(t *testing.T) {
	repo := t.TempDir()
	r := newRunner(repo)
	r.out = io.Discard
	runRoot := filepath.Join(repo, "tests/.wippy/runs/x")
	r.workspace = func(root, address string, identities []string, measured costs) (string, error) {
		return t.TempDir(), os.MkdirAll(root, 0o755)
	}
	var command []string
	r.launch = func(dir string, env, argv []string, output io.Writer) (int, error) {
		command = argv
		io.WriteString(output, "  1 passed  1ms\n")
		return 0, nil
	}
	selected := named("bee", "fixture:selected_test")
	if _, err := r.shard(shardRun{number: 1, identities: selected.names, runRoot: runRoot, toolchain: "wippy",
		cores: 2, count: 1, discovered: selected, luaCache: repo, cacheMode: "readwrite"}); err != nil {
		t.Fatal(err)
	}
	after := command[slices.Index(command, "lua.cache.mode=readwrite")+1:]
	if !slices.Equal(after, selected.names) || command[1] != "run" || filepath.Base(command[0]) != "process-guard" {
		t.Fatal(command)
	}
}

func TestFixturePreparationFinishesBeforeAnyTimedRunnerStarts(t *testing.T) {
	repo := t.TempDir()
	write(t, filepath.Join(repo, "tests/lua/_index.yaml"),
		"namespace: fixture\nentries:\n- name: test\n  source: file://body.lua\n  meta: {type: test, suite: bee_docker}\n")
	r := newRunner(repo)
	r.out = io.Discard
	ready := false
	r.prepare = func(documents []*pyjson.Object, selected map[string]bool) (float64, error) {
		if len(selected) != 1 || !selected["fixture:test"] {
			t.Error(selected)
		}
		ready = true
		return 12.5, nil
	}
	r.runShard = func(s shardRun) (shardResult, error) {
		if !ready {
			t.Error("a runner starts before the fixtures are prepared")
		}
		return shardResult{shard: 1, counts: [3]int{1, 0, 0}, summaryFound: true}, nil
	}
	o, err := parseOptions(repo, []string{"--shards", "1", "--tests"})
	if err != nil {
		t.Fatal(err)
	}
	if err := r.run(o); err != nil {
		t.Fatal(err)
	}
	reports, _ := filepath.Glob(filepath.Join(repo, "tests/.wippy/runs/*/results.json"))
	report, err := readJSON(reports[0])
	if err != nil || text(report, "fixture_seconds", "") != "12.5" {
		t.Fatal(report, err)
	}
}

func TestTimelineIncludesEntryOverheadAndExcludesStartupShutdownAndRepaints(t *testing.T) {
	selected := newEntrySet()
	selected.add("a:test", entry{suite: "bee", order: 0})
	selected.add("b:test", entry{suite: "bee", order: 1})
	clock := newTimeline(selected)
	for _, line := range []struct {
		text string
		at   float64
	}{{"  spinner bee (1/2) test  0%", 10}, {"  spinner bee (1/2) test  0%", 11}, {"    o quick case  10ms", 12},
		{"  spinner bee (2/2) test  50%", 16}, {"    o another case  10ms", 17}, {"  o bee (2) 2/2  19.0s", 19}} {
		clock.line(line.text, line.at)
	}
	clock.finish(30)
	if len(clock.durations) != 2 || clock.durations["a:test"] != 6 || clock.durations["b:test"] != 3 {
		t.Fatal(clock.durations)
	}
}

func TestCommittedEntryClockCoversOverheadWhenTerminalOutputIsBuffered(t *testing.T) {
	values := entryDurations(map[string]float64{"a:test": .01, "b:test": .02},
		map[string]float64{"a:test": .1, "b:test": 21}, map[string]float64{"a:test": 26.1})
	if len(values) != 2 || values["a:test"] != 26.1 || values["b:test"] != 21 {
		t.Fatal(values)
	}
}

func parse(t *testing.T, content string) *yamlload.Node {
	t.Helper()
	document, err := yamlload.Parse([]byte(content))
	if err != nil {
		t.Fatal(err)
	}
	return document
}

func metas(document *yamlload.Node) []*yamlload.Node {
	var found []*yamlload.Node
	for _, item := range yamlload.Items(yamlload.Get(document, "entries")) {
		found = append(found, yamlload.Get(item, "meta"))
	}
	return found
}

func declare(t *testing.T, document *yamlload.Node, measured costs, suites map[string]int) bool {
	t.Helper()
	changed, err := declareDeadlines(document, measured, suites)
	if err != nil {
		t.Fatal(err)
	}
	return changed
}

func TestWorkspaceDeclaresPreviousDefaultDeadlineAndKeepsExplicitBounds(t *testing.T) {
	document := parse(t, `{entries: [{name: implicit, meta: {type: test}}, {name: explicit, meta: {type: test, timeout: 60s}}, {name: application, meta: {type: app_test}}]}`)
	if !declare(t, document, nil, nil) {
		t.Fatal("unchanged")
	}
	found := metas(document)
	if yamlload.Text(found[0], "timeout") != "30s" || yamlload.Text(found[1], "timeout") != "60s" || yamlload.Get(found[2], "timeout") != nil {
		t.Fatal("deadlines")
	}
	if declare(t, document, nil, nil) {
		t.Fatal("a second pass changes the document")
	}
}

func TestMeasuredMetadataKeepsOneBudgetForTheSelectedSuite(t *testing.T) {
	document := parse(t, `{namespace: fixture, entries: [{name: a, meta: {type: test, suite: bee, timeout: 10s}}, {name: b, meta: {type: test, suite: bee}}, {name: helper, meta: {type: test_support, suite: bee}}]}`)
	if !declare(t, document, costs{"fixture:a": {.2, .2, .2, .2, .2}}, map[string]int{"bee": 50}) {
		t.Fatal("unchanged")
	}
	found := metas(document)
	for i, want := range [][2]string{{"6s", "50s"}, {"30s", "50s"}, {"", ""}} {
		if yamlload.Text(found[i], "timeout") != want[0] || yamlload.Text(found[i], "suite_timeout") != want[1] {
			t.Error(i, yamlload.Text(found[i], "timeout"), yamlload.Text(found[i], "suite_timeout"))
		}
	}
}

func TestHygieneWrapPreservesBodySecurityMethodAndEventIdentity(t *testing.T) {
	document := parse(t, `{namespace: fixture, entries: [{name: example, kind: function.lua, source: 'file://body.lua', method: native, meta: {type: test, timeout: 7s}, modules: [sql], imports: {test: 'wippy.test:test'}, security: {policies: [scope]}}]}`)
	if !wrapSuites(document, "file://wrapper.lua") {
		t.Fatal("unchanged")
	}
	data, err := yamlload.Marshal(document)
	if err != nil {
		t.Fatal(err)
	}
	value, err := yamlload.Load(data)
	if err != nil {
		t.Fatal(err)
	}
	entries := items(object(value), "entries")
	if len(entries) != 2 {
		t.Fatal(entries)
	}
	wrapped, body := object(entries[0]), object(entries[1])
	if member(body, "source") != "file://body.lua" || member(body, "method") != "native" ||
		!pyjson.Equal(member(body, "security"), pyjson.O("policies", []any{"scope"})) ||
		!pyjson.Equal(member(body, "imports"), pyjson.O("test", "wippy.test:test")) ||
		text(object(member(body, "meta")), "type", "") != "test_support" || member(body, "name") != "example__body" {
		t.Error("body", string(data))
	}
	if !pyjson.Equal(member(wrapped, "meta"), pyjson.O("type", "test", "timeout", "7s", "hygiene_body", "fixture:example__body")) ||
		member(wrapped, "source") != "file://wrapper.lua" || member(wrapped, "method") != "run" {
		t.Error("wrapper", string(data))
	}
	if _, secured := wrapped.Get("security"); secured {
		t.Error("the wrapper keeps the security scope")
	}
}

func TestDurationBalanceKeepsEverySuiteExactlyOnce(t *testing.T) {
	selected := named("bee", "slow", "medium", "fast", "unknown")
	groups := balance(selected, map[string]float64{"slow": 10, "medium": 6, "fast": 4}, 2)
	if !equalGroups(groups, []string{"slow", "unknown"}, []string{"medium", "fast"}) {
		t.Fatal(groups)
	}
	if len(balance(selected, nil, 99)) != len(selected.names) {
		t.Fatal("empty shards")
	}
}

func TestCISelectionUsesTheSameCompletePlanAndGlobalNumbers(t *testing.T) {
	r := newRunner("../../..")
	selected, err := discover(r.tests)
	if err != nil {
		t.Fatal(err)
	}
	durations, _, err := r.readDurations()
	if err != nil {
		t.Fatal(err)
	}
	groups := balance(selected, durations, 8)
	if len(groups) != 8 {
		t.Fatal(len(groups))
	}
	var collected []string
	for number := 1; number <= 8; number++ {
		active, err := selectShards(groups, &number)
		if err != nil || len(active) != 1 || active[0].number != number || !slices.Equal(active[0].names, groups[number-1]) {
			t.Fatal(number, err)
		}
		collected = append(collected, active[0].names...)
	}
	slices.Sort(collected)
	if !slices.Equal(collected, slices.Sorted(slices.Values(selected.names))) || len(slices.Compact(slices.Clone(collected))) != len(collected) {
		t.Fatal("the shards differ from the selection")
	}
	all, err := selectShards(groups, nil)
	if err != nil || len(all) != 8 || all[7].number != 8 {
		t.Fatal(all, err)
	}
	for _, invalid := range []int{0, 9, -1} {
		if _, err := selectShards(groups, &invalid); err == nil {
			t.Error(invalid)
		}
	}
}

func TestNativeSummaryAcceptsSuccessAndFailureFormats(t *testing.T) {
	for output, want := range map[string][]string{
		"  10 tests  1.6s": {"10", "", "", "1.6s"}, "  11 tests  601ms": {"11", "", "", "601ms"},
		"  1 tests  <1ms": {"1", "", "", "<1ms"}, "  2728 passed  37 failed  4312.1s": {"2728", "37", "", "4312.1s"},
		"  10 passed  1 failed  2 skipped  4.0s": {"10", "1", "2", "4.0s"},
	} {
		found := summary.FindAllStringSubmatch(output, -1)
		if len(found) != 1 || !slices.Equal(found[0][1:], want) {
			t.Error(output, found)
		}
	}
	if summary.MatchString("No tests found") {
		t.Error("no tests is a summary")
	}
}

func TestDockerEntriesShareOneRuntimeWithoutLosingOtherSuites(t *testing.T) {
	selected := named("bee_docker", "docker:a", "docker:b")
	selected.add("plain:a", entry{suite: "bee"})
	selected.add("plain:b", entry{suite: "bee"})
	if groups := balance(selected, nil, 3); !equalGroups(groups, []string{"docker:a", "docker:b"}, []string{"plain:a"}, []string{"plain:b"}) {
		t.Fatal(groups)
	}
}

func TestMeasureDistinguishesSameShortNameAndIgnoresSuiteTotal(t *testing.T) {
	selected := newEntrySet()
	selected.add("a:shared_test", entry{suite: "bee", order: 2})
	selected.add("b:shared_test", entry{suite: "bee", order: 1})
	output := "\x1b[2K\r  spinner bee (1/2) shared_test  0%\n    o first case  300ms\n" +
		"\x1b[2K\r  spinner bee (1/2) shared_test  0%\n    o another case  2.0s\n" +
		"\x1b[2K\r  spinner bee (2/2) shared_test  50%\n    x last case  400ms\n  x bee (3) 1 failed  99.0s\n"
	_, durations, cases := measure(output, selected)
	if len(durations) != 2 || durations["b:shared_test"] != 2.3 || durations["a:shared_test"] != .4 || len(cases) != 3 {
		t.Fatal(durations, cases)
	}
}

func TestFailuresNameEntriesWithFailedCasesOrTimeoutsButNotTheGroupTotal(t *testing.T) {
	selected := newEntrySet()
	for i, name := range []string{"a:first_test", "a:second_test", "a:third_test"} {
		selected.add(name, entry{suite: "bee", order: float64(i)})
	}
	output := "\x1b[2K\r  spinner bee (1/3) first_test  0%    o fine case  300ms\n" +
		"\x1b[2K\r  spinner bee (2/3) second_test  33%    x broken case\n" +
		"\x1b[2K\r  spinner bee (3/3) third_test  66%    x third_test\n  x bee (3) 2 failed  9.0s\n"
	if got := failures(output, selected); !slices.Equal(got, []string{"a:second_test", "a:third_test"}) {
		t.Fatal(got)
	}
}

func TestPartialLogFiltersDuplicateShortNamesBeforeMeasuring(t *testing.T) {
	output := "  Filter: b:shared_test\n  spinner bee (1/1) shared_test  100%\n    o selected case  20ms\n"
	_, durations, _ := measure(output, named("bee", "a:shared_test", "b:shared_test"))
	if len(durations) != 1 || durations["b:shared_test"] != .02 {
		t.Fatal(durations)
	}
}

func TestNativeSubstringCollisionsStayInOneShard(t *testing.T) {
	selected := named("bee", "a:application_test", "a:application_tests_test", "b:other_test")
	groups := balance(selected, nil, 3)
	if len(groups) != 2 {
		t.Fatal(groups)
	}
	for _, group := range groups {
		native := selected.matching(group).names
		slices.Sort(native)
		if !slices.Equal(native, slices.Sorted(slices.Values(group))) {
			t.Fatal(group, native)
		}
	}
}

func TestOptionsTakeSeveralPatternsAndRefuseUnknownChoices(t *testing.T) {
	o, err := parseOptions("/repo", []string{"--tests", "a", "b", "--shards=8", "--shard", "2", "--ceilings"})
	if err != nil || !slices.Equal(o.tests, []string{"a", "b"}) || o.shards != 8 || *o.shard != 2 || !o.ceilings {
		t.Fatal(o, err)
	}
	for _, args := range [][]string{{"--lua-cache-mode", "other"}, {"--measure"}, {"--shards", "x"}, {"--absent"}} {
		if _, err := parseOptions("/repo", args); err == nil || !strings.Contains(err.Error(), "run: error:") {
			t.Error(args, err)
		}
	}
	if _, err := selectTests(named("bee", "a:test"), []string{"absent"}); err == nil || !strings.Contains(err.Error(), "no test entry matches 'absent'") {
		t.Error(err)
	}
}
