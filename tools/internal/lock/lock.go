// SPDX-License-Identifier: MIT

// Package lock runs a command while holding the composed test workspace lock.
package lock

import (
	"errors"
	"os"
	"os/exec"
	"strings"
	"syscall"

	"github.com/wippyai/bee/tools/internal/cli"
)

const usage = "usage: locked [--cwd DIR] exclusive|shared LOCKFILE COMMAND [ARG...]"

type request struct {
	cwd, mode, path string
	command         []string
}

// parse reads options up to the lock file; every later argument belongs to the command.
func parse(args []string) (request, error) {
	var r request
	var positional []string
	for len(args) > 0 && len(positional) < 2 {
		arg := args[0]
		args = args[1:]
		switch {
		case arg == "--cwd" && len(args) > 0:
			r.cwd, args = args[0], args[1:]
		case strings.HasPrefix(arg, "--cwd="):
			r.cwd = strings.TrimPrefix(arg, "--cwd=")
		case strings.HasPrefix(arg, "-"):
			return r, cli.Usage("%s\nlocked: error: unrecognized argument %s", usage, arg)
		default:
			positional = append(positional, arg)
		}
	}
	if len(positional) < 2 {
		return r, cli.Usage("%s\nlocked: error: a mode and a lock file are required", usage)
	}
	r.mode, r.path, r.command = positional[0], positional[1], args
	if r.mode != "exclusive" && r.mode != "shared" {
		return r, cli.Usage("%s\nlocked: error: mode is exclusive or shared", usage)
	}
	if len(r.command) == 0 {
		return r, cli.Usage("%s\nlocked: error: a command is required", usage)
	}
	return r, nil
}

// Command holds the lock while the command runs and exits with its status.
func Command(args []string) error {
	r, err := parse(args)
	if err != nil {
		return err
	}
	file, err := os.OpenFile(r.path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	defer file.Close()
	how := syscall.LOCK_SH
	if r.mode == "exclusive" {
		how = syscall.LOCK_EX
	}
	for {
		err = syscall.Flock(int(file.Fd()), how)
		if !errors.Is(err, syscall.EINTR) {
			break
		}
	}
	if err != nil {
		return err
	}
	err = cli.Run(r.cwd, r.command[0], r.command[1:]...)
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		code := exit.ExitCode()
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			code = 256 - int(status.Signal())
		}
		return &cli.Exit{Code: code}
	}
	return err
}
