// SPDX-License-Identifier: MIT

// Package cli carries the exit status of a beetool subcommand.
package cli

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
)

// Command runs one subcommand with the arguments that follow its name.
type Command func(args []string) error

// Exit is an error with its own exit status. An empty message prints nothing.
type Exit struct {
	Code    int
	Message string
}

func (e *Exit) Error() string { return e.Message }

// Usage reports a command line the subcommand does not take, with status 2.
func Usage(format string, args ...any) error {
	return &Exit{Code: 2, Message: fmt.Sprintf(format, args...)}
}

// Status writes the error of a subcommand and returns the process exit status.
func Status(err error, stderr io.Writer) int {
	if err == nil {
		return 0
	}
	code := 1
	var exit *Exit
	if errors.As(err, &exit) {
		code = exit.Code
	}
	if message := err.Error(); message != "" {
		fmt.Fprintln(stderr, message)
	}
	return code
}

// Run executes a program in dir with the standard streams of this process.
func Run(dir, name string, args ...string) error {
	command := exec.Command(name, args...)
	command.Dir = dir
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	return command.Run()
}
