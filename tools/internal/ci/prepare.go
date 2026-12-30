// SPDX-License-Identifier: MIT

// Lua profiles are checked and their shared release seed assembled.

package ci

import (
	"bufio"
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// manifestFile is the build manifest the Makefile selected: the release one or a
// local source build's.
func manifestFile() string { return environmentOr("MANIFEST", "wippy.build.json") }

// packedManifest is the copy of it that the pack step records checksums in
// (PACKED_MANIFEST in the Makefile).
func packedManifest() string {
	name := manifestFile()
	return strings.TrimSuffix(name, filepath.Ext(name)) + ".packed.json"
}

type preparer struct {
	root string
	out  io.Writer
	// run executes a command; output returns its standard output.
	run    func(dir string, env []string, name string, args ...string) error
	output func(dir, name string, args ...string) ([]byte, error)
	// check runs one profile's command, adapter builds the release builder and
	// key fingerprints the application.
	check   func(name string, command []string, cores int, cache string) error
	adapter func() error
	key     func() (string, error)
}

func newPreparer(root string) *preparer {
	p := &preparer{root: root, out: os.Stdout, run: execute,
		output: func(dir, name string, args ...string) ([]byte, error) {
			command := exec.Command(name, args...)
			command.Dir, command.Stderr = dir, os.Stderr
			out, err := command.Output()
			if err != nil {
				err = fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
			}
			return out, err
		}}
	p.check = p.checkProfile
	p.adapter = func() error { return releaseBuilder(root) }
	p.key = New(root).ApplicationKey
	return p
}

func (p *preparer) path(name string) string { return filepath.Join(p.root, name) }

// caches separates worktree-local mutable release staging from the shared Lua cache.
func (p *preparer) caches() (cache, shared string) {
	cache = os.Getenv("RELEASE_LUA_CACHE")
	if cache == "" {
		cache = p.path(".wippy/release-lua-cache")
	}
	cache = resolved(cache)
	if shared = os.Getenv("LUA_CACHE"); shared != "" {
		shared = resolved(shared)
	}
	if shared == cache {
		shared = ""
	}
	return cache, shared
}

func (p *preparer) make(targets ...string) error {
	return p.run(p.root, os.Environ(), "make",
		append([]string{"--no-print-directory", "-o", "tools", "-o", "binary-identity"}, targets...)...)
}

// universalLines splits output at CR, LF and CRLF, so progress repaints are lines.
func universalLines(data []byte, atEnd bool) (int, []byte, error) {
	if at := bytes.IndexAny(data, "\r\n"); at >= 0 {
		if data[at] == '\r' {
			if at+1 == len(data) && !atEnd {
				return 0, nil, nil
			}
			if at+1 < len(data) && data[at+1] == '\n' {
				return at + 2, append(data[:at:at], '\n'), nil
			}
		}
		return at + 1, append(data[:at:at], '\n'), nil
	}
	if atEnd && len(data) > 0 {
		return len(data), data, nil
	}
	return 0, nil, nil
}

var printing sync.Mutex

func (p *preparer) checkProfile(name string, command []string, cores int, cache string) error {
	stats := p.path(".wippy/prepare-" + name + ".json")
	if err := os.MkdirAll(filepath.Dir(stats), 0o755); err != nil {
		return err
	}
	if err := os.Remove(stats); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	started := time.Now()
	if cores == 0 {
		cores = min(4, runtime.NumCPU())
	}
	env := append(os.Environ(), "GOMAXPROCS="+strconv.Itoa(cores), "GOGC=400", "GOMEMLIMIT=3GiB",
		"WIPPY_LUA_LINT_CACHE_STATS_FILE="+stats)
	if cache != "" {
		env = append(env, "LUA_CACHE="+cache)
	}
	reader, writer, err := os.Pipe()
	if err != nil {
		return err
	}
	defer reader.Close()
	process := exec.Command(command[0], command[1:]...)
	process.Dir, process.Env, process.Stdout, process.Stderr = p.root, env, writer, writer
	err = process.Start()
	writer.Close()
	if err != nil {
		return err
	}
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(nil, 1<<24)
	scanner.Split(universalLines)
	for scanner.Scan() {
		printing.Lock()
		fmt.Fprintf(p.out, "[%s] %s", name, scanner.Text())
		printing.Unlock()
	}
	if err := process.Wait(); err != nil {
		return fmt.Errorf("%s: %w", strings.Join(command, " "), err)
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	cached := "not reported"
	if data, err := os.ReadFile(stats); err == nil {
		value, err := pyjson.Decode(data)
		if err != nil {
			return err
		}
		cached = pyjson.Dump(value, pyjson.Format{SortKeys: true})
	}
	printing.Lock()
	defer printing.Unlock()
	fmt.Fprintf(p.out, "Prepare %s: %.2fs; Lua cache %s\n", name, time.Since(started).Seconds(), cached)
	return nil
}

// configureCache points the repository's node configuration at cache and returns
// the function that restores the file.
func (p *preparer) configureCache(cache string) (func() error, error) {
	config := p.path(".wippy.yaml")
	original, err := os.ReadFile(config)
	if err != nil {
		return nil, err
	}
	document, err := yamlload.Parse(original)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", config, err)
	}
	section := yamlload.Child(yamlload.Child(document, "lua"), "cache")
	yamlload.Set(section, "dir", cache)
	yamlload.Set(section, "max_bytes", 4294967296)
	data, err := yamlload.Marshal(document)
	if err != nil {
		return nil, err
	}
	restore := func() error { return os.WriteFile(config, original, 0o644) }
	interrupted := make(chan os.Signal, 1)
	signal.Notify(interrupted, os.Interrupt)
	done := make(chan struct{})
	go func() {
		select {
		case <-interrupted:
			_ = restore()
			os.Exit(130)
		case <-done:
		}
	}()
	if err := os.WriteFile(config, data, 0o644); err != nil {
		return nil, errors.Join(err, restore())
	}
	return func() error {
		signal.Stop(interrupted)
		close(done)
		return restore()
	}, nil
}

// selection reads the entries a workspace's registry lists; module packs resolve
// from their installed sources, which may differ from repository sources and
// fixture overlays.
func (p *preparer) selection(root string, directories []string) (selection, error) {
	wippy := p.path(".wippy/bin/wippy")
	query := func(args ...string) (any, error) {
		out, err := p.output(root, wippy, args...)
		if err != nil {
			return nil, err
		}
		return pyjson.Decode(out)
	}
	inventory, err := query("registry", "list", "--json")
	if err != nil {
		return selection{}, err
	}
	rows, ok := inventory.([]any)
	if !ok {
		return selection{}, errors.New("registry list is not a list")
	}
	sources, err := applicationSources(root, directories)
	if err != nil {
		return selection{}, err
	}
	ids := map[string]bool{}
	var missing []string
	for _, row := range rows {
		id := textField(row, "id")
		ids[id] = true
		if _, known := sources[id]; !known && slices.Contains(luaKinds, textField(row, "kind")) {
			missing = append(missing, id)
		}
	}
	loaded := make([]source, len(missing))
	failures := make([]error, len(missing))
	slots := make(chan struct{}, 4)
	var group sync.WaitGroup
	for i, id := range missing {
		slots <- struct{}{}
		group.Go(func() {
			defer func() { <-slots }()
			shown, err := query("registry", "show", id, "--json")
			if err != nil {
				failures[i] = err
				return
			}
			entry, ok := field(shown, "data").(*pyjson.Object)
			if !ok {
				failures[i] = errors.New("registry entry has no data: " + id)
				return
			}
			entry.Set("kind", field(shown, "kind"))
			loaded[i], failures[i] = sourceMetadata(entry, "")
		})
	}
	group.Wait()
	if err := errors.Join(failures...); err != nil {
		return selection{}, err
	}
	for i, id := range missing {
		sources[id] = loaded[i]
	}
	return selection{sources, ids}, nil
}

func (p *preparer) selections(fixtures bool) ([]selection, error) {
	application, err := p.selection(p.root, nil)
	if err != nil {
		return nil, err
	}
	selected := []selection{application}
	if fixtures {
		suites, err := p.selection(p.path("tests"), []string{p.path("tests/.wippy/composition/src"), p.path("tests/lua")})
		if err != nil {
			return nil, err
		}
		selected = append(selected, suites)
	}
	return selected, nil
}

func (p *preparer) commands(cache string) map[string][]string {
	command := []string{p.path(".wippy/bin/wippy"), "lint", "--memory-limit", "1G",
		"--set", "lua.cache.dir=" + cache, "--set", "lua.cache.max_bytes=4294967296"}
	targets := []string{"make", "--no-print-directory", "-o", "tools", "-o", "binary-identity"}
	return map[string][]string{
		"strict":    append(slices.Clone(targets), "LUA_CACHE="+cache, "release-pack"),
		"nonstrict": append(slices.Clone(command), "--set", "lua.type_system.enabled=true", "--set", "lua.type_system.strict=false"),
		"fixtures":  append(slices.Clone(targets), "-o", "fixture-install", "LUA_CACHE="+cache, "fixture-lint"),
		"default":   command,
	}
}

func (p *preparer) exportProfile(profile, cache, fingerprint string) error {
	selections, err := p.selections(profile == "fixtures")
	if err != nil {
		return err
	}
	if err := retainCurrent(p.out, cache, selections); err != nil {
		return err
	}
	record := p.path(".wippy/profile.json")
	if err := os.MkdirAll(filepath.Dir(record), 0o755); err != nil {
		return err
	}
	content := pyjson.Dump(pyjson.O("profile", profile, "source_fingerprint", fingerprint), pyjson.Format{})
	if err := os.WriteFile(record, []byte(content), 0o644); err != nil {
		return err
	}
	return writeArchive(p.path(".wippy/"+profile+".tar"), "", func(a *archive) error {
		if err := a.add(record, ".wippy/profile.json"); err != nil {
			return err
		}
		if err := a.add(cache, ".wippy/lua-cache"); err != nil {
			return err
		}
		if profile != "strict" {
			return nil
		}
		for _, name := range []string{"dist/bee.wapp", packedManifest(), "src/env/identity/_index.yaml"} {
			if err := a.add(p.path(name), name); err != nil {
				return err
			}
		}
		return nil
	})
}

func (p *preparer) assemble(cache string, fixtures bool) error {
	selected, err := p.selections(fixtures)
	if err != nil {
		return err
	}
	module := p.path(".wippy/release-module")
	if err := os.RemoveAll(module); err != nil {
		return err
	}
	seed := p.path(".wippy/application-seed")
	if err := exportSeed(p.out, cache, seed, selected[0]); err != nil {
		return err
	}
	if err := retainCurrent(p.out, cache, selected); err != nil {
		return err
	}
	if err := p.adapter(); err != nil {
		return err
	}
	env := append(os.Environ(), "BEE_RELEASE_LUA_CACHE="+seed, "BEE_RELEASE_EXPORT="+module)
	return p.run(p.root, env, p.path(".wippy/bin/bee-release-builder"), "build", packedManifest(), "-o", "dist/bee")
}

func (p *preparer) prepare(revision, profile string, assemble bool) (err error) {
	cache, shared := p.caches()
	if err := os.MkdirAll(cache, 0o755); err != nil {
		return err
	}
	fingerprint, err := p.key()
	if err != nil {
		return err
	}
	if err := os.Remove(p.path(".wippy/cache/application.tar")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	restore, err := p.configureCache(cache)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, restore()) }()
	identity := []string{"--no-print-directory", "binary-identity"}
	if revision != "" {
		identity = append(identity, "REVISION="+revision)
	}
	if err := p.run(p.root, os.Environ(), "make", identity...); err != nil {
		return err
	}
	if err := p.run(p.root, os.Environ(), p.path(".wippy/bin/wippy"), "install"); err != nil {
		return err
	}
	fixtures := assemble || profile == "fixtures"
	if fixtures {
		if err := p.make("fixture-install"); err != nil {
			return err
		}
	}
	if info, err := os.Stat(filepath.Join(shared, "v1/entries")); shared != "" && err == nil && info.IsDir() {
		selections, err := p.selections(fixtures)
		if err != nil {
			return err
		}
		hydrated, err := hydrateCache(shared, cache, selections)
		if err != nil {
			return err
		}
		fmt.Fprintf(p.out, "Hydrated release Lua cache %s: %d entries from %s\n", filepath.Base(cache), hydrated, filepath.Base(shared))
	}
	checks := p.commands(cache)
	if profile != "" {
		if err := p.check(profile, checks[profile], 0, cache); err != nil {
			return err
		}
		return p.exportProfile(profile, cache, fingerprint)
	}
	if !assemble {
		var group sync.WaitGroup
		failures := make([]error, 2)
		for i, name := range []string{"strict", "nonstrict"} {
			group.Go(func() { failures[i] = p.check(name, checks[name], 1, cache) })
		}
		group.Wait()
		if failures[0] != nil {
			return failures[0]
		}
		if failures[1] != nil {
			return failures[1]
		}
	}
	if err := p.check("default", checks["default"], 0, cache); err != nil {
		return err
	}
	return p.assemble(cache, assemble)
}

func (p *preparer) command(args []string) error {
	flags := flag.NewFlagSet("prepare", flag.ContinueOnError)
	revision := flags.String("revision", "", "source revision")
	profile := flags.String("profile", "", "check one profile: strict, nonstrict or fixtures")
	assemble := flags.Bool("assemble", false, "assemble the checked profiles")
	if err := flags.Parse(args); err != nil {
		return &cli.Exit{Code: 2}
	}
	if flags.NArg() > 0 || *profile != "" && !slices.Contains(profileNames, *profile) {
		return cli.Usage("usage: prepare [--revision REVISION] [--profile %s] [--assemble]", strings.Join(profileNames, "|"))
	}
	return p.prepare(*revision, *profile, *assemble)
}

// Prepare checks Lua profiles and assembles their shared release seed.
func Prepare(args []string) error {
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	return newPreparer(root).command(args)
}
