// SPDX-License-Identifier: MIT

package pin

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"

	"github.com/wippyai/bee/tools/internal/cli"
)

var commit = regexp.MustCompile(`^[0-9a-f]{7,40}$`)

func git(env []string, args ...string) (string, error) {
	command := exec.Command("git", args...)
	command.Env = env
	out, err := command.Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return "", fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(exit.Stderr)))
	}
	return strings.TrimSpace(string(out)), err
}

// pseudoVersion is the Go pseudo-version of a commit of this repository.
func pseudoVersion(revision string) (string, error) {
	stamp, err := git([]string{"TZ=UTC", "PATH=/usr/bin:/bin"},
		"show", "-s", "--format=%cd", "--date=format-local:%Y%m%d%H%M%S", revision)
	if err != nil {
		return "", err
	}
	full, err := git(os.Environ(), "rev-parse", revision)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("v0.0.0-%s-%.12s", stamp, full), nil
}

// Native writes the pseudo-version of one Bee commit into every native entry of
// wippy.build.json. The release build fetches the native module at that
// version, so the commit must be pushed and must contain the native packages
// the manifest names.
func Native(args []string) error {
	if len(args) != 1 || !commit.MatchString(args[0]) {
		return cli.Usage("usage: native_pin.py <bee commit>")
	}
	version, err := pseudoVersion(args[0])
	if err != nil {
		return err
	}
	manifest, text, err := readManifest(manifestFile)
	if err != nil {
		return err
	}
	entries, err := objects(manifest, "native")
	if err != nil {
		return err
	}
	for _, entry := range entries {
		entry.Set("version", version)
	}
	if err := rewrite(manifestFile, manifest, text); err != nil {
		return err
	}
	fmt.Println(version)
	return nil
}
