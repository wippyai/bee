// SPDX-License-Identifier: MIT

package host

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime/debug"
	"testing"

	"github.com/stretchr/testify/require"
	envapi "github.com/wippyai/runtime/api/env"
)

func resolver() hostResolver {
	return hostResolver{
		lookPath: func(name string) (string, error) {
			if name == "claude" {
				return "/usr/local/bin/claude", nil
			}
			return "", errors.New("not found")
		},
		homeDir:          func() (string, error) { return "/work/person", nil },
		getwd:            func() (string, error) { return "/work/person/project", nil },
		executable:       func() (string, error) { return "/work/person/.local/bin/bee", nil },
		environmentNames: func() []string { return []string{"HOME", "PATH"} },
	}
}

func TestHostEnvironmentNamesTheRunningBeeAndItsFolders(t *testing.T) {
	storage, err := newHostEnvironment(resolver())
	require.NoError(t, err)
	ctx := context.Background()
	for name, want := range map[string]string{"self": "/work/person/.local/bin/bee", "home": "/work/person", "cwd": "/work/person/project"} {
		got, err := storage.Get(ctx, name)
		require.NoError(t, err)
		require.Equal(t, want, got, name)
	}
}

func TestHostEnvironmentListsVariableNamesWithoutValues(t *testing.T) {
	storage, err := newHostEnvironment(resolver())
	require.NoError(t, err)
	raw, err := storage.Get(context.Background(), "environment_names")
	require.NoError(t, err)
	var names []string
	require.NoError(t, json.Unmarshal([]byte(raw), &names))
	require.Equal(t, []string{"HOME", "PATH"}, names)
}

func TestHostEnvironmentResolvesInstalledExecutablesOnly(t *testing.T) {
	storage, err := newHostEnvironment(resolver())
	require.NoError(t, err)
	ctx := context.Background()
	path, err := storage.Get(ctx, "claude")
	require.NoError(t, err)
	require.Equal(t, "/usr/local/bin/claude", path)
	_, err = storage.Get(ctx, "codex")
	require.ErrorIs(t, err, envapi.ErrVariableNotFound)
	for _, unsafe := range []string{"", ".", "..", "/bin/sh", "a/b", "..sh"} {
		_, err = storage.Get(ctx, unsafe)
		require.ErrorIs(t, err, envapi.ErrVariableNotFound, unsafe)
	}
}

func TestHostEnvironmentIsReadOnly(t *testing.T) {
	storage, err := newHostEnvironment(resolver())
	require.NoError(t, err)
	require.Error(t, storage.Set(context.Background(), "self", "/tmp/other"))
	require.Error(t, storage.Delete(context.Background(), "self"))
}

func TestHostEnvironmentRefusesRelativeFacts(t *testing.T) {
	broken := resolver()
	broken.executable = func() (string, error) { return "bee", nil }
	_, err := newHostEnvironment(broken)
	require.Error(t, err)
}

func TestComponentLoadsAfterTheEnvironmentRegistry(t *testing.T) {
	deps := New().DependsOn()
	for _, name := range deps {
		if name == "env" {
			return
		}
	}
	t.Fatalf("bee.host depends on %v, want the env component that creates the environment registry", deps)
}

func TestHostEnvironmentExposesResolvedBinaryIdentity(t *testing.T) {
	r := resolver()
	r.buildInfo = func() (*debug.BuildInfo, bool) {
		return &debug.BuildInfo{Deps: []*debug.Module{
			{Path: "github.com/wippyai/runtime", Version: "v0.1.14-0.20261007011850-2bb9e144ab06"},
			{Path: "github.com/wippyai/bee/native", Version: "v0.0.0-20261007013720-bdd1c66d0ea1"},
			{Path: "example.test/native", Version: "v1.2.3"},
		}}, true
	}
	storage, err := newHostEnvironment(r)
	require.NoError(t, err)
	raw, err := storage.Get(context.Background(), "binary_identity")
	require.NoError(t, err)
	var got map[string]any
	require.NoError(t, json.Unmarshal([]byte(raw), &got))
	require.Equal(t, "v0.1.14-0.20261007011850-2bb9e144ab06", got["runtime_commit"])
	require.Equal(t, "github.com/wippyai/bee/native", got["native_module"])
	require.Equal(t, "v0.0.0-20261007013720-bdd1c66d0ea1", got["native_version"])
	require.Equal(t, map[string]any{
		"github.com/wippyai/runtime":    "v0.1.14-0.20261007011850-2bb9e144ab06",
		"github.com/wippyai/bee/native": "v0.0.0-20261007013720-bdd1c66d0ea1",
		"example.test/native":           "v1.2.3",
	}, got["native_modules"])
}

func TestHostEnvironmentOmitsUnverifiableBinaryIdentity(t *testing.T) {
	for _, info := range []*debug.BuildInfo{nil, {Deps: []*debug.Module{
		{Path: "github.com/wippyai/runtime", Version: "v1.2.3", Replace: &debug.Module{Path: "../runtime"}},
		{Path: "github.com/wippyai/bee/native", Version: "v1.0.0"},
	}}} {
		r := resolver()
		r.buildInfo = func() (*debug.BuildInfo, bool) { return info, info != nil }
		storage, err := newHostEnvironment(r)
		require.NoError(t, err)
		facts, err := storage.List(context.Background())
		require.NoError(t, err)
		require.NotContains(t, facts, "binary_identity")
	}
}

func TestHostEnvironmentNamesTheBootItRunsIn(t *testing.T) {
	booted := resolver()
	booted.bootID = func() (string, error) { return "9f1c2d3e-4b5a-4c6d-8e7f-0a1b2c3d4e5f", nil }
	storage, err := newHostEnvironment(booted)
	require.NoError(t, err)
	got, err := storage.Get(context.Background(), "boot_id")
	require.NoError(t, err)
	require.Equal(t, "9f1c2d3e-4b5a-4c6d-8e7f-0a1b2c3d4e5f", got)
}

func TestHostEnvironmentOmitsAnUnreadableBoot(t *testing.T) {
	for name, read := range map[string]func() (string, error){
		"unsupported": nil,
		"failed":      func() (string, error) { return "", errors.New("boot identity unavailable") },
		"empty":       func() (string, error) { return "", nil },
	} {
		unbooted := resolver()
		unbooted.bootID = read
		storage, err := newHostEnvironment(unbooted)
		require.NoError(t, err, name)
		_, err = storage.Get(context.Background(), "boot_id")
		require.ErrorIs(t, err, envapi.ErrVariableNotFound, name)
	}
}

func TestHostEnvironmentDefaultsProjectRootToCwd(t *testing.T) {
	for name, lookup := range map[string]func() (string, bool){
		"nil":   nil,
		"unset": func() (string, bool) { return "", false },
		"empty": func() (string, bool) { return "", true },
	} {
		r := resolver()
		r.projectRoot = lookup
		storage, err := newHostEnvironment(r)
		require.NoError(t, err, name)
		got, err := storage.Get(context.Background(), "project_root")
		require.NoError(t, err, name)
		require.Equal(t, "/work/person/project", got, name)
	}
}

func TestHostEnvironmentAcceptsCanonicalProjectRootDirectory(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	require.NoError(t, err)
	dir := filepath.Join(base, "projects")
	require.NoError(t, os.Mkdir(dir, 0o700))

	for name, value := range map[string]string{
		"exact":    dir,
		"trailing": dir + string(os.PathSeparator),
	} {
		r := resolver()
		r.projectRoot = func() (string, bool) { return value, true }
		storage, err := newHostEnvironment(r)
		require.NoError(t, err, name)
		got, err := storage.Get(context.Background(), "project_root")
		require.NoError(t, err, name)
		require.Equal(t, dir, got, name)
		require.Error(t, storage.Set(context.Background(), "project_root", "/tmp/other"))
		require.Error(t, storage.Delete(context.Background(), "project_root"))
	}
}

func TestHostEnvironmentRefusesInvalidProjectRoot(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	require.NoError(t, err)
	realDir := filepath.Join(base, "real")
	require.NoError(t, os.Mkdir(realDir, 0o700))
	nestedDir := filepath.Join(realDir, "child")
	require.NoError(t, os.Mkdir(nestedDir, 0o700))
	file := filepath.Join(base, "file")
	require.NoError(t, os.WriteFile(file, []byte("x"), 0o600))
	linkDir := filepath.Join(base, "link")
	require.NoError(t, os.Symlink(realDir, linkDir))

	cases := map[string]string{
		"relative":       "projects",
		"whitespace":     " " + realDir + " ",
		"spaces-only":    "   ",
		"nul":            realDir + "\x00bad",
		"newline":        realDir + "\nbad",
		"root":           string(os.PathSeparator),
		"traversal-up":   nestedDir + "/..",
		"traversal-raw":  realDir + "/../real",
		"traversal-dot":  realDir + "/./child",
		"missing":        filepath.Join(base, "missing"),
		"file":           file,
		"symlink-leaf":   linkDir,
		"symlink-parent": filepath.Join(linkDir, "child"),
	}
	for name, value := range cases {
		r := resolver()
		r.projectRoot = func() (string, bool) { return value, true }
		_, err := newHostEnvironment(r)
		require.Error(t, err, name)
	}
}
