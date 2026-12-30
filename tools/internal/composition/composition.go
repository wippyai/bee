// SPDX-License-Identifier: MIT

// Package composition composes the application copy and fixtures the Lua suites
// load. Seams come from the bee.process:seams binding. The CI fingerprint covers
// every repository path named here.
package composition

import (
	"bytes"
	"compress/gzip"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// Copy is a source tree or file and its place under tests/.wippy.
type Copy struct{ Source, Destination string }

// Copies are the parts of the composition. The composition is a module root like
// the repository: its manifest lies beside src, so module-relative directories
// resolve as they do in a pack. A tree comes before the trees composed inside it.
var Copies = []Copy{
	{"src", "composition/src"},
	{"drivers/src", "composition-drivers"},
	{"wippy.yaml", "composition/wippy.yaml"},
	{"tests/fixtures/memory", "composition/src/test_memory"},
	{"tests/fixtures/persist/retained", "composition/src/test_retained"},
}

// Host is the unit host's declaration.
const Host = "tests/fixtures/harness/host.yaml"

// Snapshots are the published package snapshots the Lua inspection suites load,
// by library name.
var Snapshots = []struct{ Name, Path string }{
	{"root_pack", "tests/fixtures/hub/root_pack.json.gz"},
	{"libraries", "tests/fixtures/hub/libraries.json.gz"},
}

// Sources lists every repository path the composition reads.
func Sources() []string {
	var sources []string
	for _, c := range Copies {
		sources = append(sources, c.Source)
	}
	sources = append(sources, Host)
	for _, snapshot := range Snapshots {
		sources = append(sources, snapshot.Path)
	}
	return sources
}

// hostEnvironment writes the unit host facts, with the Claude fixture as the
// installed claude and the tests workspace's state directory. A shard rewrites
// that directory to its copy of the workspace.
func hostEnvironment(root string) error {
	tests := filepath.Join(root, "tests")
	document, err := yamlload.File(filepath.Join(root, Host))
	if err != nil {
		return err
	}
	var values *yamlload.Node
	for _, entry := range yamlload.Items(yamlload.Get(document, "entries")) {
		if yamlload.Text(entry, "name") == "environment" {
			values = yamlload.Get(yamlload.Get(entry, "data"), "values")
		}
	}
	if values == nil {
		return errors.New(Host + " declares no environment values")
	}
	yamlload.Set(values, "claude", filepath.Join(tests, "fixtures/harness/bin/claude"))
	yamlload.Set(values, "opencode", filepath.Join(tests, "fixtures/harness/bin/opencode"))
	yamlload.Set(values, "state_dir", filepath.Join(tests, ".wippy"))
	target := filepath.Join(tests, ".wippy/composition/src/harness/host/_index.yaml")
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	return yamlload.Write(target, document)
}

// packages expands the immutable published package snapshots.
func packages(root string) error {
	for _, snapshot := range Snapshots {
		compressed, err := os.ReadFile(filepath.Join(root, snapshot.Path))
		if err != nil {
			return err
		}
		reader, err := gzip.NewReader(bytes.NewReader(compressed))
		if err != nil {
			return err
		}
		encoded, err := io.ReadAll(reader)
		if err != nil {
			return err
		}
		if strings.Contains(string(encoded), "]====]") {
			return errors.New(snapshot.Path + " holds the Lua string terminator")
		}
		target := filepath.Join(root, "tests/lua/hub", snapshot.Name+"_data.lua")
		if err := os.WriteFile(target, []byte("return {encoded = [====["+string(encoded)+"]====]}\n"), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func compose(root string) error {
	if err := packages(root); err != nil {
		return err
	}
	state := filepath.Join(root, "tests/.wippy")
	for _, name := range []string{"composition", "composition-drivers"} {
		if err := os.RemoveAll(filepath.Join(state, name)); err != nil {
			return err
		}
	}
	for _, c := range Copies {
		origin, target := filepath.Join(root, c.Source), filepath.Join(state, c.Destination)
		info, err := os.Stat(origin)
		if err != nil {
			return err
		}
		if info.IsDir() {
			err = fsutil.CopyTree(origin, target, fsutil.CopyFile)
		} else {
			err = fsutil.CopyFile(origin, target)
		}
		if err != nil {
			return err
		}
	}
	return hostEnvironment(root)
}

// Compose rebuilds the composition of the repository at root while holding its
// lock exclusively.
func Compose(root string) error {
	state := filepath.Join(root, "tests/.wippy")
	if err := os.MkdirAll(state, 0o755); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(state, "composition.lock"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	return compose(root)
}

// Command composes the repository in the working directory.
func Command([]string) error {
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	return Compose(root)
}
