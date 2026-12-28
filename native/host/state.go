// SPDX-License-Identifier: MIT

package host

import (
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"
	"sync"
)

// sourceState is where a node run from source keeps its state, below the
// working folder.
const sourceState = ".wippy"

var announced struct {
	sync.Mutex
	state string
}

// AnnounceState names the state directory of the node this process is about
// to run. The application host calls it before the node's components load.
func AnnounceState(dir string) {
	announced.Lock()
	defer announced.Unlock()
	announced.state = dir
}

// AnnouncedState is the state directory the application host named, or empty
// in a run without one.
func AnnouncedState() string {
	announced.Lock()
	defer announced.Unlock()
	return announced.state
}

// resolveStateDir is the state directory as an absolute path with every link
// followed, keeping the names that do not exist yet.
func resolveStateDir(cwd, dir string) (string, error) {
	if dir == "" {
		dir = filepath.Join(cwd, sourceState)
	}
	if !filepath.IsAbs(dir) {
		return "", errors.New("host state_dir must be an absolute path")
	}
	existing, rest := filepath.Clean(dir), ""
	for {
		resolved, err := filepath.EvalSymlinks(existing)
		if err == nil {
			state := filepath.Join(resolved, rest)
			if state == filepath.Dir(state) {
				return "", errors.New("host state_dir must not be a filesystem root")
			}
			return state, nil
		}
		if !errors.Is(err, fs.ErrNotExist) || existing == filepath.Dir(existing) {
			return "", fmt.Errorf("resolve host state_dir: %w", err)
		}
		existing, rest = filepath.Dir(existing), filepath.Join(filepath.Base(existing), rest)
	}
}
