// SPDX-License-Identifier: MIT

package host

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
	envapi "github.com/wippyai/runtime/api/env"
)

func stateFact(t *testing.T, cwd, announced string) (string, error) {
	t.Helper()
	fixture := resolver()
	fixture.getwd = func() (string, error) { return cwd, nil }
	fixture.stateDir = func() string { return announced }
	storage, err := newHostEnvironment(fixture)
	if err != nil {
		return "", err
	}
	return storage.Get(context.Background(), "state_dir")
}

func TestTheStateDirectoryIsTheAnnouncedOneResolved(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	require.NoError(t, err)
	for _, name := range []string{".bee", ".wippy"} {
		state := filepath.Join(root, name+"-project", name)
		require.NoError(t, os.MkdirAll(state, 0o700))
		link := filepath.Join(root, name+"-link")
		require.NoError(t, os.Symlink(filepath.Dir(state), link))

		got, err := stateFact(t, root, filepath.Join(link, name))
		require.NoError(t, err)
		require.Equal(t, state, got)

		got, err = stateFact(t, root, filepath.Join(link, "later", name))
		require.NoError(t, err)
		require.Equal(t, filepath.Join(filepath.Dir(state), "later", name), got, "names that do not exist yet are kept")
	}
}

func TestASourceRunKeepsItsStateBelowTheWorkingFolder(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	require.NoError(t, err)
	got, err := stateFact(t, root, "")
	require.NoError(t, err)
	require.Equal(t, filepath.Join(root, ".wippy"), got)
}

func TestAnUnusableStateDirectoryIsRefused(t *testing.T) {
	root := t.TempDir()
	for _, announced := range []string{"relative/.bee", string(filepath.Separator)} {
		_, err := stateFact(t, root, announced)
		require.Error(t, err, announced)
		require.NotErrorIs(t, err, envapi.ErrVariableNotFound, announced)
	}
}
