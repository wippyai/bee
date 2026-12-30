//go:build linux

// SPDX-License-Identifier: MIT

// Command beetest runs the repository's Lua suites and boot checks from the
// repository root. Invoked as process-guard it guards one shard's processes.
package main

import (
	"os"
	"path/filepath"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/runner"
)

var commands = map[string]cli.Command{
	"run":            runner.Run,
	"budgets":        runner.Budgets,
	"boot":           runner.Boot,
	"boot-lifecycle": runner.BootLifecycle,
}

func run(name string, args []string) error {
	if filepath.Base(name) == "process-guard" {
		return runner.Guard(args)
	}
	if len(args) > 0 {
		if command, known := commands[args[0]]; known {
			return command(args[1:])
		}
	}
	return cli.Usage("usage: beetest <boot|boot-lifecycle|budgets|run> [arguments]")
}

func main() {
	os.Exit(cli.Status(run(os.Args[0], os.Args[1:]), os.Stderr))
}
