// SPDX-License-Identifier: MIT

// Package idletimers holds the source guard that keeps an idle node free of
// periodic timers.
package idletimers

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

// tickers are the files that create a repeating ticker, each stopping when
// nothing it shows changes.
var tickers = []string{
	"src/apps/processes/app/app.lua",
	"src/harness/app/picker.lua",
}

var periodic = regexp.MustCompile(`time\.ticker\(|:ticker\(|\bevery\s*=|\btick_ms\b|\bpoll_ms\b|SWEEP_INTERVAL_MS`)

func TestOnlyNamedFilesCreateARepeatingTimer(t *testing.T) {
	root := filepath.Join("..", "..")
	var found []string
	require.NoError(t, filepath.WalkDir(filepath.Join(root, "src"), func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || !strings.HasSuffix(path, ".lua") {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if periodic.Match(data) {
			relative, err := filepath.Rel(root, path)
			if err != nil {
				return err
			}
			found = append(found, filepath.ToSlash(relative))
		}
		return nil
	}))
	sort.Strings(found)
	require.Equal(t, tickers, found)
}
