// SPDX-License-Identifier: MIT

// Command beetool is the repository's build and check tooling. The Makefile
// runs it from the repository root; paths resolve against the working
// directory.
package main

import (
	"os"
	"slices"
	"strings"

	"github.com/wippyai/bee/tools/internal/ci"
	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/composition"
	"github.com/wippyai/bee/tools/internal/corpus"
	"github.com/wippyai/bee/tools/internal/hygiene"
	"github.com/wippyai/bee/tools/internal/identity"
	"github.com/wippyai/bee/tools/internal/lock"
	"github.com/wippyai/bee/tools/internal/pin"
	"github.com/wippyai/bee/tools/internal/release"
)

var commands = map[string]cli.Command{
	"ci":              ci.Command,
	"compose":         composition.Command,
	"prepare":         ci.Prepare,
	"release-builder": ci.ReleaseBuilder,
	"toolchain":       ci.Toolchain,
	"corpus":          corpus.Command,
	"hygiene":         hygiene.Command,
	"local-manifest":  pin.Local,
	"locked":          lock.Command,
	"binary-identity": identity.Command,
	"hub-publish":     release.HubPublish,
	"native-pin":      pin.Native,
	"release-version": pin.ReleaseVersion,
	"runtime-pin":     pin.Runtime,
	"verify-target":   release.VerifyTarget,
}

func run(args []string) error {
	if len(args) > 0 {
		if command, known := commands[args[0]]; known {
			return command(args[1:])
		}
	}
	names := make([]string, 0, len(commands))
	for name := range commands {
		names = append(names, name)
	}
	slices.Sort(names)
	return cli.Usage("usage: beetool <%s> [arguments]", strings.Join(names, "|"))
}

func main() {
	os.Exit(cli.Status(run(os.Args[1:]), os.Stderr))
}
