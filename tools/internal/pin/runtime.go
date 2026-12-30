// SPDX-License-Identifier: MIT

package pin

import (
	"regexp"

	"github.com/wippyai/bee/tools/internal/cli"
)

var fullCommit = regexp.MustCompile(`^[0-9a-f]{40}$`)

// Runtime writes the runtime commit of the release into wippy.build.json. The
// Makefile moves the native module's runtime requirement with it.
func Runtime(args []string) error {
	if len(args) != 1 || !fullCommit.MatchString(args[0]) {
		return cli.Usage("usage: runtime_pin.py <40-character runtime commit>")
	}
	manifest, text, err := readManifest(manifestFile)
	if err != nil {
		return err
	}
	runtime, err := object(manifest, "runtime")
	if err != nil {
		return err
	}
	runtime.Set("version", args[0])
	return rewrite(manifestFile, manifest, text)
}
