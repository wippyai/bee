// SPDX-License-Identifier: MIT

package runner

import (
	"bytes"
	"cmp"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	// The SQLite driver the product's runtime links.
	_ "github.com/rqlite/go-sqlite3"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
)

type options struct {
	wippy, luaCache, luaCacheMode string
	shards                        int
	shard                         *int
	tests, measure                []string
	updateDurations, ceilings     bool
	recordBudgets                 bool
}

const runUsage = "usage: run [--wippy FILE] [--lua-cache DIR] [--lua-cache-mode readonly|readwrite] [--shards N] [--shard N]\n" +
	"           [--tests [PATTERN ...]] [--measure LOG ...] [--update-durations] [--ceilings] [--record-budgets]"

func usageError(format string, args ...any) error {
	return cli.Usage("%s\nrun: error: %s", runUsage, fmt.Sprintf(format, args...))
}

// parseOptions reads the command line; --tests takes any number of patterns and
// --measure at least one log.
func parseOptions(repo string, args []string) (options, error) {
	o := options{wippy: filepath.Join(repo, ".wippy/bin/wippy"), luaCache: filepath.Join(repo, ".wippy/lua-cache"),
		luaCacheMode: "readwrite", shards: max(1, runtime.NumCPU()/4)}
	for len(args) > 0 {
		name, value, joined := strings.Cut(args[0], "=")
		args = args[1:]
		take := func() (string, error) {
			if joined {
				return value, nil
			}
			if len(args) == 0 {
				return "", usageError("argument %s: expected one argument", name)
			}
			next := args[0]
			args = args[1:]
			return next, nil
		}
		many := func() []string {
			var values []string
			if joined {
				return []string{value}
			}
			for len(args) > 0 && !strings.HasPrefix(args[0], "--") {
				values = append(values, args[0])
				args = args[1:]
			}
			return values
		}
		integer := func() (int, error) {
			text, err := take()
			if err != nil {
				return 0, err
			}
			number, err := strconv.Atoi(text)
			if err != nil {
				return 0, usageError("argument %s: invalid int value: '%s'", name, text)
			}
			return number, nil
		}
		var err error
		switch name {
		case "--wippy":
			o.wippy, err = take()
		case "--lua-cache":
			o.luaCache, err = take()
		case "--lua-cache-mode":
			if o.luaCacheMode, err = take(); err == nil && o.luaCacheMode != "readonly" && o.luaCacheMode != "readwrite" {
				err = usageError("argument --lua-cache-mode: invalid choice: '%s'", o.luaCacheMode)
			}
		case "--shards":
			o.shards, err = integer()
		case "--shard":
			var number int
			if number, err = integer(); err == nil {
				o.shard = &number
			}
		case "--tests":
			o.tests = many()
		case "--measure":
			if o.measure = many(); len(o.measure) == 0 {
				err = usageError("argument --measure: expected at least one argument")
			}
		case "--update-durations":
			o.updateDurations = true
		case "--ceilings":
			o.ceilings = true
		case "--record-budgets":
			o.recordBudgets = true
		default:
			err = usageError("unrecognized arguments: %s", name)
		}
		if err != nil {
			return o, err
		}
	}
	return o, nil
}

type shardResult struct {
	shard, code  int
	counts       [3]int
	seconds      float64
	durations    map[string]float64
	caseSeconds  map[string]float64
	cases        []caseTime
	failed       []string
	breakdown    *pyjson.Object
	failure      string
	summaryFound bool
}

func floats(values map[string]float64) *pyjson.Object {
	names := make([]string, 0, len(values))
	for name := range values {
		names = append(names, name)
	}
	slices.Sort(names)
	out := pyjson.O()
	for _, name := range names {
		out.Set(name, values[name])
	}
	return out
}

func strings2any(values []string) []any {
	out := make([]any, len(values))
	for i, value := range values {
		out[i] = value
	}
	return out
}

func (r shardResult) object() *pyjson.Object {
	cases := []any{}
	for _, c := range r.cases {
		cases = append(cases, pyjson.O("suite", c.suite, "test", c.test, "seconds", c.seconds))
	}
	breakdown := r.breakdown
	if breakdown == nil {
		breakdown = pyjson.O()
	}
	return pyjson.O("shard", r.shard, "code", r.code, "counts", []any{r.counts[0], r.counts[1], r.counts[2]},
		"seconds", r.seconds, "durations", floats(r.durations), "case_seconds", floats(r.caseSeconds), "cases", cases,
		"failed", strings2any(r.failed), "timing_breakdown", breakdown, "failure", r.failure, "summary_found", r.summaryFound)
}

type shardRun struct {
	number      int
	identities  []string
	runRoot     string
	toolchain   string
	cores       int
	count       int
	discovered  *entrySet
	reservation io.Closer
	address     string
	luaCache    string
	cacheMode   string
	ceilings    bool
	docker      bool
}

// runner runs a shard plan of the repository's suites.
type runner struct {
	layout
	out       io.Writer
	docker    daemon
	runShard  func(shardRun) (shardResult, error)
	workspace func(root, address string, identities []string, measured costs) (string, error)
	// prepare installs the Docker fixtures of the selected entries.
	prepare func(documents []*pyjson.Object, selected map[string]bool) (float64, error)
	// launch starts the shard's command, sends its output and returns its status.
	launch func(dir string, env, command []string, output io.Writer) (int, error)
}

func newRunner(repo string) *runner {
	r := &runner{layout: repositoryLayout(repo), out: os.Stdout, docker: newDaemon(), launch: launch}
	r.runShard = r.shard
	r.prepare = r.docker.prepare
	r.workspace = r.layout.workspace
	return r
}

func exitCode(err error) (int, error) {
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		return 0, err
	}
	if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		return -int(status.Signal()), nil
	}
	return exit.ExitCode(), nil
}

func launch(dir string, env, command []string, output io.Writer) (int, error) {
	process := exec.Command(command[0], command[1:]...)
	process.Dir, process.Env, process.Stdout, process.Stderr = dir, env, output, output
	return exitCode(process.Run())
}

// timed records the output in the log and dates each completed line.
type timed struct {
	log     io.Writer
	clock   *timeline
	started time.Time
	pending []byte
}

func (t *timed) Write(chunk []byte) (int, error) {
	if _, err := t.log.Write(chunk); err != nil {
		return 0, err
	}
	now := time.Since(t.started).Seconds()
	data := append(t.pending, chunk...)
	for {
		at := bytes.IndexAny(data, "\r\n")
		if at < 0 {
			break
		}
		t.clock.line(pytext.Decode(data[:at]), now)
		data = data[at+1:]
	}
	t.pending = append([]byte(nil), data...)
	return len(chunk), nil
}

func lastSummary(clean string) ([3]int, bool) {
	found := summary.FindAllStringSubmatch(clean, -1)
	var counts [3]int
	if len(found) == 0 {
		return counts, false
	}
	for i := range counts {
		counts[i], _ = strconv.Atoi(found[len(found)-1][i+1])
	}
	return counts, true
}

// timings reads the entry costs the hygiene owner of a shard committed.
func timings(database string) (completed map[string]float64, breakdown *pyjson.Object, err error) {
	completed, breakdown = map[string]float64{}, pyjson.O()
	if _, err := os.Stat(database); errors.Is(err, fs.ErrNotExist) {
		return completed, breakdown, nil
	}
	connection, err := sql.Open("sqlite3", "file:"+database+"?mode=ro")
	if err != nil {
		return nil, nil, err
	}
	defer connection.Close()
	columns := map[string]bool{}
	rows, err := connection.Query("SELECT name FROM pragma_table_info('bee_test_suite_timings')")
	if err != nil {
		return nil, nil, err
	}
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return nil, nil, err
		}
		columns[name] = true
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil || len(columns) == 0 {
		return completed, breakdown, err
	}
	query := "SELECT entry_id, seconds, NULL, NULL FROM bee_test_suite_timings"
	if columns["body_seconds"] {
		query = "SELECT entry_id, seconds, body_seconds, hygiene_seconds FROM bee_test_suite_timings"
	}
	if rows, err = connection.Query(query); err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var entry string
		var seconds float64
		var body, hygiene sql.NullFloat64
		if err := rows.Scan(&entry, &seconds, &body, &hygiene); err != nil {
			return nil, nil, err
		}
		completed[entry] = seconds
		if columns["body_seconds"] {
			optional := func(value sql.NullFloat64) any {
				if value.Valid {
					return value.Float64
				}
				return nil
			}
			breakdown.Set(entry, pyjson.O("body", optional(body), "hygiene", optional(hygiene)))
		}
	}
	return completed, breakdown, rows.Err()
}

func (r *runner) shard(s shardRun) (shardResult, error) {
	started := time.Now()
	root := filepath.Join(s.runRoot, fmt.Sprintf("shard-%02d", s.number))
	var measured costs
	if s.ceilings {
		measured = costs{}
	}
	scratch, err := r.workspace(root, s.address, s.identities, measured)
	if s.reservation != nil {
		err = errors.Join(err, s.reservation.Close())
	}
	if err != nil {
		return shardResult{}, err
	}
	home := filepath.Join(scratch, "home")
	binaries := filepath.Join(root, "fixtures/harness/bin")
	env := []string{"HOME=" + home, "XDG_CONFIG_HOME=" + filepath.Join(home, ".config"),
		"XDG_DATA_HOME=" + filepath.Join(home, ".local/share"), "XDG_CACHE_HOME=" + filepath.Join(home, ".cache"),
		"WIPPY_CACHE_DIR=" + filepath.Join(r.repo, ".wippy/cache/tests"), "TMPDIR=" + filepath.Join(scratch, "tmp"),
		"LANG=C.UTF-8", "NO_COLOR=", "PATH=" + binaries + ":" + filepath.Join(scratch, "bin") + ":/usr/bin:/bin",
		"BEE_FIXTURE_BIN=" + binaries, "BEE_FIXTURE_STREAMS=" + filepath.Join(root, "fixtures/drivers"),
		"BEE_FIXTURE_HOOK_COMMAND=" + filepath.Join(binaries, "gateway-client"),
		"CLAUDE_CONFIG_DIR=" + filepath.Join(scratch, "shell/claude"), "CODEX_HOME=" + filepath.Join(scratch, "shell/codex"),
		"ANTHROPIC_API_KEY=fixture-shell-value-not-a-key",
		"GOMAXPROCS=" + strconv.Itoa(min(4, max(2, int(math.Ceil(float64(s.cores)/float64(s.count))))))}
	command := []string{filepath.Join(root, guardPath), "run", s.toolchain, "test", "--memory-limit", "1G", "--host", "bee:terminal",
		"--set", "lua.cache.dir=" + s.luaCache, "--set", "lua.cache.mode=" + s.cacheMode}
	command = append(command, slices.Sorted(slices.Values(s.identities))...)
	logPath := filepath.Join(root, "output.log")
	log, err := os.Create(logPath)
	if err != nil {
		return shardResult{}, err
	}
	defer log.Close()
	selected := s.discovered.subset(s.identities)
	clock := newTimeline(selected)
	code, err := r.launch(root, env, command, &timed{log: log, clock: clock, started: time.Now()})
	if err != nil {
		return shardResult{}, err
	}
	// The clock of the last entry ends with the process.
	clock.finish(time.Since(started).Seconds())
	var leaked []string
	if s.docker {
		if leaked, err = r.docker.teardown(root); err != nil {
			return shardResult{}, err
		}
	}
	data, err := os.ReadFile(logPath)
	if err != nil {
		return shardResult{}, err
	}
	output := pytext.Universal(pytext.Decode(data))
	clean, caseDurations, cases := measure(output, selected)
	result := shardResult{shard: s.number, code: code, cases: cases, caseSeconds: caseDurations, failed: failures(output, selected)}
	result.counts, result.summaryFound = lastSummary(clean)
	if _, after, found := strings.Cut(clean, "  Failures\n"); found {
		before, _, _ := strings.Cut(after, "\n  FAILED")
		result.failure = pytext.Strip(before)
	}
	result.durations = entryDurations(clock.durations, caseDurations, nil)
	completed, breakdown, err := timings(filepath.Join(root, ".wippy/hygiene.db"))
	if err != nil {
		return shardResult{}, err
	}
	for name, value := range completed {
		result.durations[name] = value
	}
	result.breakdown = breakdown
	if result.code == 0 && slices.ContainsFunc(s.identities, func(name string) bool { _, done := completed[name]; return !done }) {
		result.code, result.failure = 1, "missing suite hygiene completion"
	}
	if result.code == 0 && len(leaked) > 0 {
		result.code = 1
		result.failure = "the shard's node left Docker containers, removed at teardown: " + strings.Join(leaked, ", ")
	}
	if err := writeIndented(filepath.Join(root, "timings.json"), floats(result.durations)); err != nil {
		return shardResult{}, err
	}
	result.seconds = time.Since(started).Seconds()
	relative, err := filepath.Rel(r.repo, logPath)
	if err != nil {
		return shardResult{}, err
	}
	fmt.Fprintf(r.out, "Shard %02d: %d passed, %d failed, %.1fs (%s)\n", s.number, result.counts[0], result.counts[1], result.seconds, relative)
	if result.code != 0 && result.failure == "" {
		runes := []rune(clean)
		result.failure = string(runes[max(0, len(runes)-8000):])
	}
	return result, nil
}

func (r *runner) readDurations() (map[string]float64, []string, error) {
	recorded, err := readOptional(r.durations())
	if err != nil {
		return nil, nil, err
	}
	durations := map[string]float64{}
	for _, name := range recorded.Keys() {
		value, err := number(member(recorded, name))
		if err != nil {
			return nil, nil, fmt.Errorf("invalid duration for %s", name)
		}
		durations[name] = value
	}
	return durations, slices.Clone(recorded.Keys()), nil
}

// remeasure merges the durations of earlier runner logs into the balancing map.
func (r *runner) remeasure(logs []string, discovered *entrySet) error {
	durations, order, err := r.readDurations()
	if err != nil {
		return err
	}
	set := func(name string, value float64) {
		if _, known := durations[name]; !known {
			order = append(order, name)
		}
		durations[name] = value
	}
	var cases []caseTime
	for _, log := range logs {
		data, err := os.ReadFile(log)
		if err != nil {
			return err
		}
		_, values, measured := measure(pytext.Universal(pytext.Decode(data)), discovered)
		timing := filepath.Join(filepath.Dir(log), "timings.json")
		if recorded, err := readJSON(timing); err == nil {
			values = map[string]float64{}
			for _, name := range recorded.Keys() {
				if values[name], err = number(member(recorded, name)); err != nil {
					return fmt.Errorf("invalid duration for %s", name)
				}
			}
		} else if !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		for _, name := range floats(values).Keys() {
			set(name, values[name])
		}
		cases = append(cases, measured...)
	}
	if err := writeIndented(r.durations(), floats(durations)); err != nil {
		return err
	}
	fmt.Fprintln(r.out, "Slowest 30 suites:")
	slices.SortStableFunc(order, func(a, b string) int { return cmp.Compare(durations[b], durations[a]) })
	for _, name := range order[:min(30, len(order))] {
		fmt.Fprintf(r.out, "%8.3fs %s\n", durations[name], name)
	}
	fmt.Fprintln(r.out, "Slowest 30 tests:")
	slices.SortStableFunc(cases, func(a, b caseTime) int { return cmp.Compare(b.seconds, a.seconds) })
	for _, c := range cases[:min(30, len(cases))] {
		fmt.Fprintf(r.out, "%8.3fs %s > %s\n", c.seconds, c.suite, c.test)
	}
	return nil
}

func selectTests(discovered *entrySet, patterns []string) (*entrySet, error) {
	if len(patterns) == 0 {
		patterns = []string{""}
	}
	selected := newEntrySet()
	for _, pattern := range patterns {
		matched := discovered.matching([]string{pattern})
		if len(matched.names) == 0 {
			return nil, usageError("no test entry matches '%s'", pattern)
		}
		for _, name := range matched.names {
			selected.add(name, matched.by[name])
		}
	}
	return selected, nil
}

func runID() (string, error) {
	var id [16]byte
	if _, err := rand.Read(id[:]); err != nil {
		return "", err
	}
	id[6], id[8] = id[6]&0x0f|0x40, id[8]&0x3f|0x80
	return hex.EncodeToString(id[:]), nil
}

func absolute(path string) (string, error) {
	full, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	if target, err := filepath.EvalSymlinks(full); err == nil {
		return target, nil
	}
	return full, nil
}

func loadAverage() float64 {
	data, err := os.ReadFile("/proc/loadavg")
	if err != nil {
		return 0
	}
	first, _, _ := strings.Cut(string(data), " ")
	load, _ := strconv.ParseFloat(first, 64)
	return load
}

func (r *runner) run(o options) error {
	discovered, err := discover(r.tests)
	if err != nil {
		return err
	}
	durations, _, err := r.readDurations()
	if err != nil {
		return err
	}
	if len(o.measure) > 0 {
		return r.remeasure(o.measure, discovered)
	}
	if o.shards < 1 {
		return usageError("--shards must be positive")
	}
	if o.recordBudgets && !o.ceilings {
		return usageError("--record-budgets measures under --ceilings, so measured budgets never censor their own samples")
	}
	selected, err := selectTests(discovered, o.tests)
	if err != nil {
		return err
	}
	groups := balance(selected, durations, o.shards)
	active, err := selectShards(groups, o.shard)
	if err != nil {
		return usageError("%s", err)
	}
	activeEntries := map[string]bool{}
	var indexes []string
	for _, s := range active {
		for _, name := range s.names {
			activeEntries[name] = true
			indexes = append(indexes, filepath.Join(filepath.Dir(discovered.by[name].source), "_index.yaml"))
		}
	}
	slices.SortFunc(indexes, pathOrder)
	var documents []*pyjson.Object
	for _, index := range slices.Compact(indexes) {
		document, err := loadDocument(index)
		if err != nil {
			return err
		}
		documents = append(documents, document)
	}
	fixtureSeconds, err := r.prepare(documents, activeEntries)
	if err != nil {
		return err
	}
	id, err := runID()
	if err != nil {
		return err
	}
	runRoot := filepath.Join(r.tests, ".wippy/runs", id)
	if err := os.MkdirAll(runRoot, 0o755); err != nil {
		return err
	}
	plan := make([]any, len(groups))
	for i, group := range groups {
		plan[i] = strings2any(group)
	}
	if err := writeIndented(filepath.Join(runRoot, "plan.json"), plan); err != nil {
		return err
	}
	toolchain, err := absolute(o.wippy)
	if err != nil {
		return err
	}
	cache, err := absolute(o.luaCache)
	if err != nil {
		return err
	}
	started := time.Now()
	suites := 0
	for _, s := range active {
		suites += len(s.names)
	}
	fmt.Fprintf(r.out, "Running %d suites in %d isolated shards from the %d-shard plan; load %.1f\n",
		suites, len(active), len(groups), loadAverage())
	// Every shard's gateway port stays reserved until its workspace is copied.
	reservations := make([]net.Listener, 0, len(active))
	defer func() {
		for _, listener := range reservations {
			_ = listener.Close()
		}
	}()
	for range active {
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return err
		}
		reservations = append(reservations, listener)
	}
	results := make([]shardResult, len(active))
	failed := make([]error, len(active))
	var group sync.WaitGroup
	for i, s := range active {
		members := map[string]bool{}
		for _, name := range s.names {
			members[name] = true
		}
		job := shardRun{number: s.number, identities: s.names, runRoot: runRoot, toolchain: toolchain,
			cores: runtime.NumCPU(), count: len(active), discovered: discovered,
			reservation: reservations[i], address: reservations[i].Addr().String(), luaCache: cache,
			cacheMode: o.luaCacheMode, ceilings: o.ceilings, docker: dockerRequired(documents, members)}
		group.Go(func() { results[i], failed[i] = r.runShard(job) })
	}
	group.Wait()
	if err := errors.Join(failed...); err != nil {
		return err
	}
	elapsed := time.Since(started).Seconds()
	reports := []any{}
	for _, result := range results {
		reports = append(reports, result.object())
	}
	report := pyjson.O("fixture_seconds", fixtureSeconds, "seconds", elapsed, "results", reports)
	if err := writeIndented(filepath.Join(runRoot, "results.json"), report); err != nil {
		return err
	}
	return r.report(o, results, report, elapsed, durations)
}

func (r *runner) report(o options, results []shardResult, report *pyjson.Object, elapsed float64, durations map[string]float64) error {
	if slices.ContainsFunc(results, func(s shardResult) bool { return s.failure != "" }) {
		fmt.Fprint(r.out, "\n  Failures\n\n")
	}
	var totals [3]int
	bad := false
	for _, result := range results {
		if result.failure != "" {
			fmt.Fprintln(r.out, result.failure)
		}
		for i := range totals {
			totals[i] += result.counts[i]
		}
		bad = bad || result.code != 0 || result.counts[1] != 0 || !result.summaryFound
	}
	verdict := "PASSED"
	if bad {
		verdict = "FAILED"
	}
	fmt.Fprintln(r.out, verdict)
	line := fmt.Sprintf("%d passed", totals[0])
	if totals[1] != 0 {
		line += fmt.Sprintf("  %d failed", totals[1])
	}
	if totals[2] != 0 {
		line += fmt.Sprintf("  %d skipped", totals[2])
	}
	fmt.Fprintf(r.out, "%s  %.1fs\n", line, elapsed)
	if o.recordBudgets {
		if err := recordBudgets(r.budgets(), []*pyjson.Object{report}); err != nil {
			return err
		}
	}
	if o.updateDurations && !bad {
		for _, result := range results {
			for name, value := range result.durations {
				durations[name] = value
			}
		}
		if err := writeIndented(r.durations(), floats(durations)); err != nil {
			return err
		}
	}
	if bad {
		return &cli.Exit{Code: 1}
	}
	return nil
}

// Run runs the suites of the repository in the working directory.
func Run(args []string) error {
	repo, err := os.Getwd()
	if err != nil {
		return err
	}
	o, err := parseOptions(repo, args)
	if err != nil {
		return err
	}
	return newRunner(repo).run(o)
}

// Budgets appends the passing costs of runner results to the budget samples.
func Budgets(args []string) error {
	if len(args) == 0 {
		return cli.Usage("usage: budgets RESULTS...")
	}
	repo, err := os.Getwd()
	if err != nil {
		return err
	}
	var reports []*pyjson.Object
	for _, path := range args {
		report, err := readJSON(path)
		if err != nil {
			return err
		}
		reports = append(reports, report)
	}
	return recordBudgets(repositoryLayout(repo).budgets(), reports)
}
