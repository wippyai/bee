// SPDX-License-Identifier: MIT

// The application boots with strict security and fresh node state. The ordinary
// suite composition disables owner scheduling; these workspaces load only the
// boot and residency tests, so real backlog probes run without those seams or
// the suite's synthetic contract owners.

package runner

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// check is a failed boot expectation.
func check(ok bool, format string, args ...any) {
	if !ok {
		panic(bootFailure{fmt.Errorf(format, args...)})
	}
}

func must(err error) {
	if err != nil {
		panic(bootFailure{err})
	}
}

type bootFailure struct{ error }

func recovered(err *error) {
	if value := recover(); value != nil {
		failure, ok := value.(bootFailure)
		if !ok {
			panic(value)
		}
		*err = failure.error
	}
}

type bootRun struct {
	repo, toolchain, root string
	// cache and mode configure the Lua cache, when given.
	cache, mode string
	out         io.Writer
}

func (b bootRun) path(name string) string { return filepath.Join(b.repo, name) }

func copyTree(source, destination string) {
	must(fsutil.CopyTree(source, destination, fsutil.CopyFile))
}

// copyInto copies a file into a directory under its own name.
func copyInto(source, directory string) {
	must(fsutil.CopyFile(source, filepath.Join(directory, filepath.Base(source))))
}

func copyTo(source, destination string) { must(fsutil.CopyFile(source, destination)) }

func makeDirectory(path string) { must(os.MkdirAll(path, 0o755)) }

func put(path string, content []byte) { must(os.WriteFile(path, content, 0o644)) }

func get(path string) string {
	data, err := os.ReadFile(path)
	must(err)
	return string(data)
}

func yamlFile(path string) *yamlload.Node {
	document, err := yamlload.File(path)
	must(err)
	return document
}

func writeYAML(path string, value any) { must(yamlload.Write(path, value)) }

// keep selects the named entries of an index document, all of which must exist.
func keep(document *yamlload.Node, names ...string) []*yamlload.Node {
	var entries []*yamlload.Node
	for _, item := range yamlload.Items(yamlload.Get(document, "entries")) {
		if slices.Contains(names, yamlload.Text(item, "name")) {
			entries = append(entries, item)
		}
	}
	check(len(entries) == len(names), "the index declares %d of %v", len(entries), names)
	return entries
}

func entryNamed(document *yamlload.Node, name string) *yamlload.Node {
	found, err := namedEntry(document, name)
	must(err)
	return found
}

func source(entry *yamlload.Node) string {
	return strings.TrimPrefix(yamlload.Text(entry, "source"), "file://")
}

func indexDocument(namespace string, entries []*yamlload.Node) map[string]any {
	return map[string]any{"version": "1.0", "namespace": namespace, "entries": entries}
}

var dispatchKinds = []string{"registry.entry", "ns.dependency", "ns.requirement", "ns.definition", "security.scope"}

func (b bootRun) configuration(application, cluster string) map[string]any {
	return map[string]any{
		"version":   "1.0",
		"registry":  map[string]any{"dispatch_internal_kinds": dispatchKinds},
		"workspace": map[string]any{"replacements": map[string]any{"bee/bee": application, "bee/drivers": b.path("drivers/src")}},
		"cluster":   map[string]any{"name": cluster},
	}
}

// command runs a boot and returns its combined output and status.
func command(dir string, env []string, timeout time.Duration, name string, args ...string) (stdout, stderr string, code int, expired bool) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	var out, problems strings.Builder
	process := exec.CommandContext(ctx, name, args...)
	process.Dir, process.Env, process.Stdout, process.Stderr = dir, env, &out, &problems
	process.WaitDelay = time.Second
	code, err := exitCode(process.Run())
	if ctx.Err() != nil {
		return out.String(), problems.String(), code, true
	}
	must(err)
	return pytext.Universal(out.String()), pytext.Universal(problems.String()), code, false
}

func finished(dir string, env []string, timeout time.Duration, name string, args ...string) (string, int) {
	out, problems, code, expired := command(dir, env, timeout, name, args...)
	check(!expired, "%s %v: no exit within %s\n%s%s", name, args, timeout, out, problems)
	return out + problems, code
}

func database(path string) *sql.DB {
	connection, err := sql.Open("sqlite3", path)
	must(err)
	return connection
}

func (b bootRun) strictTest(suites ...string) []string {
	return append([]string{"-c", "test", "--host", "bee:terminal", "--set", "security.strict_mode=true",
		"-o", "bee:terminal:hide_logs=false", "-o", "bee:gateway_listener:addr=127.0.0.1:0"}, suites...)
}

func (b bootRun) restartedAttachment(root, workspace string, env []string) {
	connection := database(filepath.Join(root, "bee.db"))
	for _, query := range []string{"SELECT 1 FROM _migrations WHERE id = 'bee.persist:state_writer'", "SELECT 1 FROM bee_node_desktops"} {
		var found int
		err := connection.QueryRow(query).Scan(&found)
		check(err == nil, "%s: %v", query, err)
	}
	must(connection.Close())
	indexPath := filepath.Join(workspace, "lua/_index.yaml")
	unbound := get(indexPath)
	index := yamlFile(indexPath)
	yamlload.Set(entryNamed(index, "dependency"), "parameters",
		[]map[string]string{{"name": "seams", "value": "bee.tests.support:seam"}})
	writeYAML(indexPath, index)
	output, code := func() (string, int) {
		defer put(indexPath, []byte(unbound))
		return finished(workspace, env, 60*time.Second, b.toolchain, b.strictTest("bee.tests.node:attach_restart_test")...)
	}()
	put(filepath.Join(root, "attach-restart.log"), []byte(output))
	check(code == 0, "%s", output)
	fmt.Fprintln(b.out, "PASS: display attaches after its first watched owner exits on a restarted node")
}

func (b bootRun) futureWriter(root, workspace, application string, env []string) {
	path := filepath.Join(root, "bee.db")
	connection := database(path)
	var description string
	must(connection.QueryRow("SELECT description FROM _migrations WHERE id = 'bee.persist:state_writer'").Scan(&description))
	writer, err := pyjson.Decode([]byte(description))
	must(err)
	record := object(writer)
	check(record != nil, "state writer is not an object: %s", description)
	record.Set("version", "0.2.0-dev")
	_, err = connection.Exec("UPDATE _migrations SET description = ? WHERE id = 'bee.persist:state_writer'",
		pyjson.Dump(record, pyjson.Format{}))
	must(err)
	_, err = connection.Exec("INSERT INTO _migrations(id, description) VALUES (?, ?)", "future.schema:unknown", "future state schema")
	must(err)
	must(connection.Close())
	indexPath := filepath.Join(application, "src/persist/_index.yaml")
	index := yamlFile(indexPath)
	yamlload.Append(yamlload.Get(entryNamed(index, "state_refusal"), "modules"), "time")
	writeYAML(indexPath, index)
	script := filepath.Join(application, "src/persist/state_refusal.lua")
	put(script, []byte("local time = require(\"time\")\n"+strings.ReplaceAll(get(script),
		"    assert(io.eprint(message))", "    time.sleep(\"50ms\")\n    assert(io.eprint(message))")))
	stdout, stderr, code, expired := command(workspace, env, 10*time.Second, b.toolchain, "run", "--silent", "-x", "bee.node:headless",
		"--host", "bee:terminal", "--set", "security.strict_mode=true", "-o", "bee:gateway_listener:addr=127.0.0.1:0")
	output := stdout + stderr
	put(filepath.Join(root, "future-refusal.log"), []byte(output))
	check(!expired, "future-writer refusal must finish cleanup and exit within 10 seconds")
	check(code == 1, "future-writer refusal exit=%d: %s", code, output)
	for _, wanted := range []string{"Bee refuses to start:", root, "was written by Bee 0.2.0-dev",
		"Install Bee containing schema future.schema:unknown or newer"} {
		check(strings.Contains(output, wanted), "%s", output)
	}
	check(!strings.Contains(output, "is running") && !strings.Contains(output, "no such table"), "%s", output)
	fmt.Fprintln(b.out, "PASS: future writer prints its refusal before clean non-zero shutdown")
}

type damageKind struct{ name, description string }

var damages = []damageKind{
	{"corrupt", "a corrupt diagnostics file"}, {"read-only", "a read-only diagnostics folder"},
	{"file", "a file at the diagnostics folder path"},
	{"linked-inside", "a diagnostics file linked to another file in the folder"},
	{"linked-outside", "a diagnostics file linked out of the folder"},
	{"linked-folder", "a link to a folder at the diagnostics folder path"},
}

const emptyRing = `{"last":0,"opened":0,"entries":[]}`

// linkTarget is the file or folder a damage's link names.
func linkTarget(root, damaged string) string {
	switch damaged {
	case "linked-inside":
		return filepath.Join(root, "diagnostics/other.json")
	case "linked-outside":
		return filepath.Join(root, "linked.json")
	case "linked-folder":
		return filepath.Join(root, "linked")
	}
	return ""
}

// damage leaves the node a diagnostics folder it cannot use, or a damaged state folder.
func damage(directory, damaged string) {
	if damaged == "file" {
		put(directory, []byte("not a folder"))
		return
	}
	target := linkTarget(filepath.Dir(directory), damaged)
	if damaged == "linked-folder" {
		must(os.Mkdir(target, 0o700))
		must(os.Symlink(target, directory))
		return
	}
	must(os.Mkdir(directory, 0o755))
	ring := filepath.Join(directory, "ring.json")
	if target != "" {
		put(target, []byte(emptyRing))
		relative, err := filepath.Rel(directory, target)
		must(err)
		must(os.Symlink(relative, ring))
		return
	}
	if damaged == "corrupt" {
		put(ring, []byte(strings.Repeat("not a ring", 512)))
	} else {
		must(os.Chmod(directory, 0o500))
	}
}

// addUnavailableSuite loads the case that keeps and reads a cause on the booted node.
func (b bootRun) addUnavailableSuite(source, damaged string) {
	entries := keep(yamlFile(b.path("tests/lua/diagnostics/_index.yaml")), "unavailable_test_policy", "unavailable_test")
	diagnostics := filepath.Join(source, "diagnostics")
	must(os.Mkdir(diagnostics, 0o755))
	copyInto(b.path("tests/lua/diagnostics/unavailable_test.lua"), diagnostics)
	for _, entry := range entries {
		if yamlload.Text(entry, "name") == "unavailable_test" {
			yamlload.Set(yamlload.Get(entry, "meta"), "type", "test")
			yamlload.Set(entry, "method", "run_"+strings.ReplaceAll(damaged, "-", "_"))
		}
	}
	writeYAML(filepath.Join(diagnostics, "_index.yaml"), indexDocument("bee.tests.diagnostics", entries))
}

func nodeEnvironment(home, temporary, root, cache, processors string) []string {
	env := []string{"HOME=" + home, "XDG_CONFIG_HOME=" + filepath.Join(home, ".config"),
		"XDG_DATA_HOME=" + filepath.Join(home, ".local/share"), "XDG_CACHE_HOME=" + filepath.Join(home, ".cache"),
		"PATH=/usr/bin:/bin", "LANG=C.UTF-8", "BEE_DB=" + filepath.Join(root, "bee.db"),
		"BEE_DIAGNOSTICS_ROOT=" + filepath.Join(root, "diagnostics"), "BEE_ENV=" + filepath.Join(root, "bee.env"),
		"GOMAXPROCS=" + processors}
	if temporary != "" {
		env = append(env, "TMPDIR="+temporary)
	}
	if cache != "" {
		env = append(env, "WIPPY_CACHE_DIR="+cache, "GOMEMLIMIT=1GiB")
	}
	return env
}

func mode(path string) fs.FileMode {
	info, err := os.Stat(path)
	must(err)
	return info.Mode().Perm()
}

func isLink(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode()&fs.ModeSymlink != 0
}

// boot runs one boot of the application: healthy, with a failing backlog probe,
// or over a damaged diagnostics folder.
func (b bootRun) boot(fault bool, damaged damageKind) (code int, err error) {
	defer recovered(&err)
	name := damaged.name
	if name == "" {
		name = "healthy"
		if fault {
			name = "failing-probe"
		}
	}
	root := filepath.Join(b.root, name)
	must(os.RemoveAll(root))
	application := filepath.Join(root, "application")
	copyTree(b.path("src"), filepath.Join(application, "src"))
	copyInto(b.path("wippy.yaml"), application)
	if fault {
		gatewayIndex := filepath.Join(application, "src/gateway/service/_index.yaml")
		document := yamlFile(gatewayIndex)
		backlog := entryNamed(document, "backlog")
		yamlload.Set(backlog, "source", "file://boot_backlog_probe.lua")
		if yamlload.Get(backlog, "modules") == nil {
			yamlload.Set(backlog, "modules", []string{})
		}
		yamlload.Append(yamlload.Get(backlog, "modules"), "sql")
		copyInto(b.path("tests/lua/node/boot_backlog_probe.lua"), filepath.Dir(gatewayIndex))
		writeYAML(gatewayIndex, document)
	}
	workspace := filepath.Join(root, "workspace")
	lua := filepath.Join(workspace, "lua")
	makeDirectory(lua)
	entries := keep(yamlFile(b.path("tests/lua/node/_index.yaml")),
		"boot_residency_test", "idle_services_test", "attach_restart_test", "seams")
	for _, entry := range entries {
		copyInto(b.path("tests/lua/node/"+source(entry)), lua)
		// The display boot case claims a desktop, so it runs in this fresh runtime.
		yamlload.Set(yamlload.Child(entry, "meta"), "type", "test")
		if yamlload.Text(entry, "name") == "boot_residency_test" {
			if fault {
				yamlload.Set(entry, "method", "run_fault")
			}
			if damaged.name != "" {
				yamlload.Set(entry, "method", "run_unkept")
			}
		}
	}
	entries = append(entries, yamlload.New(map[string]string{"name": "dependency", "kind": "ns.dependency", "component": "bee/bee", "version": "*"}))
	writeYAML(filepath.Join(lua, "_index.yaml"), indexDocument("bee.tests.node", entries))
	// The restarted-attachment check binds the application's seams to the suites'
	// binding; other boots run unbound.
	support := yamlFile(b.path("tests/lua/support/_index.yaml"))
	bound := keep(support, "seam", "controllers", "boot_seam_areas")
	supportSource := filepath.Join(lua, "support")
	must(os.Mkdir(supportSource, 0o755))
	for _, entry := range bound {
		copyInto(b.path("tests/lua/support/"+source(entry)), supportSource)
		if yamlload.Text(entry, "name") == "seam" {
			yamlload.Set(entry, "imports", map[string]string{"areas": "bee.tests.support:boot_seam_areas"})
		}
	}
	yamlload.Set(support, "entries", sequence(bound))
	writeYAML(filepath.Join(supportSource, "_index.yaml"), support)
	gateway := yamlFile(b.path("tests/lua/gateway/_index.yaml"))
	probes := keep(gateway, "effects_scope_probe", "effects_scope_test")
	gatewaySource := filepath.Join(lua, "gateway")
	must(os.Mkdir(gatewaySource, 0o755))
	for _, entry := range probes {
		copyInto(b.path("tests/lua/gateway/"+source(entry)), gatewaySource)
		if meta := yamlload.Get(entry, "meta"); yamlload.Text(meta, "type") == "boot_test" {
			yamlload.Set(meta, "type", "test")
		}
	}
	yamlload.Set(gateway, "entries", sequence(probes))
	writeYAML(filepath.Join(gatewaySource, "_index.yaml"), gateway)
	if damaged.name != "" && damaged.name != "file" {
		b.addUnavailableSuite(lua, damaged.name)
	}
	copyTo(b.path("tests/wippy.lock"), filepath.Join(workspace, "wippy.lock"))
	configuration := b.configuration(application, "bee-boot-"+filepath.Base(b.root)+"-"+name)
	lintCache := map[string]any{}
	if b.cache != "" {
		cache, err := absolute(b.cache)
		must(err)
		lintCache = map[string]any{"cache": map[string]any{"dir": cache, "mode": b.mode}}
	}
	configuration["lua"] = lintCache
	writeYAML(filepath.Join(workspace, ".wippy.yaml"), configuration)
	makeDirectory(filepath.Join(workspace, ".wippy"))
	must(os.Symlink(b.path("tests/.wippy/vendor"), filepath.Join(workspace, ".wippy/vendor")))
	home, temporary := filepath.Join(root, "home"), filepath.Join(root, "tmp")
	must(os.Mkdir(home, 0o755))
	must(os.Mkdir(temporary, 0o755))
	if fault {
		connection := database(filepath.Join(root, "bee.db"))
		_, err := connection.Exec("CREATE TABLE bee_test_boot_probe (attempt INTEGER NOT NULL)")
		must(err)
		must(connection.Close())
	}
	env := nodeEnvironment(home, temporary, root, b.path(".wippy/cache/boot"), "2")
	diagnostics := filepath.Join(root, "diagnostics")
	if damaged.name != "" {
		damage(diagnostics, damaged.name)
	}
	suites := []string{"bee.tests.node:boot_residency_test"}
	if damaged.name != "" && damaged.name != "file" {
		suites = append(suites, "bee.tests.diagnostics:unavailable_test")
	} else {
		suites = append(suites, "bee.tests.node:idle_services_test", "bee.tests.gateway:effects_scope_test")
	}
	log, code := finished(workspace, env, 60*time.Second, b.toolchain, b.strictTest(suites...)...)
	put(filepath.Join(root, "output.log"), []byte(log))
	if fault && code == 0 {
		check(strings.Count(log, "Demand backlog probe failed") >= 2, "probe failures were not reported")
		check(strings.Contains(log, "bee.gateway.service:external_service") && strings.Contains(log, "injected Gateway boot backlog failure"), "%s", log)
	}
	if damaged.name == "read-only" {
		must(os.Chmod(diagnostics, 0o700))
	}
	if damaged.name == "file" {
		check(code != 0, "the node booted over a file at the diagnostics folder path:\n%s", log)
		check(strings.Contains(log, "bee:diagnostics_files") && strings.Contains(log, "not a directory"), "%s", log)
		check(get(diagnostics) == "not a folder", "the file at the diagnostics path changed")
		fmt.Fprintln(b.out, "PASS: a node with "+damaged.description+" refuses to boot and leaves the file as it is")
		return 0, nil
	}
	ring := filepath.Join(diagnostics, "ring.json")
	switch {
	case code != 0:
		fmt.Fprintln(b.out, log)
	case damaged.name != "":
		target := linkTarget(root, damaged.name)
		if damaged.name == "linked-folder" {
			held := filepath.Join(target, "ring.json")
			check(mode(held) == 0o600 && strings.Contains(get(held), "unavailable-one"), "%s", held)
		} else if target != "" {
			check(isLink(ring), "%s is no link", ring)
			check(get(target) == emptyRing, "a write followed the link")
		}
		check(strings.Contains(log, "answers keeping and reading with what the damage leaves"), "%s", log)
		if damaged.name == "corrupt" {
			check(strings.Count(log, "The diagnostics file could not be used and was replaced") == 1, "%s", log)
			check(!strings.Contains(log, "not a ring"), "%s", log)
		}
		fmt.Fprintln(b.out, "PASS: a node boots with "+damaged.description+" and answers for its diagnostics")
	default:
		if _, err := os.Stat(ring); err == nil {
			check(mode(ring) == 0o600, "%o", mode(ring))
			check(mode(diagnostics) == 0o700, "%o", mode(diagnostics))
		} else {
			check(errors.Is(err, fs.ErrNotExist) && fault, "the healthy node kept its boot cause in no file")
		}
		if fault {
			fmt.Fprintln(b.out, "PASS: failing probe retries without restarting Hive or losing its display")
		} else {
			fmt.Fprintln(b.out, "PASS: fresh strict boot retains resident names, serves a display desktop and dispatches Gateway effects")
			b.restartedAttachment(root, workspace, env)
			b.futureWriter(root, workspace, application, env)
		}
	}
	return code, nil
}

func sourceOf(entry *yamlload.Node) string { return source(entry) }

func sequence(entries []*yamlload.Node) *yamlload.Node {
	node := yamlload.New([]any{})
	node.Style = 0
	node.Content = entries
	return node
}

// Boot runs `TOOLCHAIN [LUA_CACHE [MODE]]`: a healthy boot, a failing probe and
// every diagnostics damage.
func Boot(args []string) error {
	if len(args) < 1 {
		return cli.Usage("usage: boot TOOLCHAIN [LUA_CACHE [MODE]]")
	}
	repo, err := os.Getwd()
	if err != nil {
		return err
	}
	toolchain, err := absolute(args[0])
	if err != nil {
		return err
	}
	id, err := runID()
	if err != nil {
		return err
	}
	b := bootRun{repo: repo, toolchain: toolchain, root: filepath.Join(repo, "tests/.wippy/boot", id), mode: "readwrite", out: os.Stdout}
	if len(args) > 1 {
		b.cache = args[1]
	}
	if len(args) > 2 {
		b.mode = args[2]
	}
	worst := 0
	cases := []struct {
		fault   bool
		damaged damageKind
	}{{false, damageKind{}}, {true, damageKind{}}}
	for _, damaged := range damages {
		cases = append(cases, struct {
			fault   bool
			damaged damageKind
		}{false, damaged})
	}
	for i, c := range cases {
		code, err := b.boot(c.fault, c.damaged)
		if err != nil {
			return err
		}
		if i == 0 || code > worst {
			worst = code
		}
	}
	if worst != 0 {
		return &cli.Exit{Code: worst & 0xff}
	}
	return nil
}
