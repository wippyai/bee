// Package stub is the agent CLI Bee finds on PATH in a harness run. It answers
// the version, help and login probes of a driver and, started in a window,
// shows a prompt and replies to every line. The agy stub also reports its
// state and calls Bee's tools, as agy.go describes. No stub calls a model.
package stub

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// Flag selects stub mode in a binary that carries the stubs.
const Flag = "-e2e-stub"

// Names are the CLIs a stub stands in for.
var Names = []string{"agy", "claude", "codex"}

var versions = map[string]string{"agy": "1.6.4", "claude": "Claude Code 2.1.296", "codex": "codex-cli 0.160.1"}

// Help texts are the captured ones of the driver fixtures.
var helps = map[string]string{
	"agy --help":               "agy-1.3.5-help.txt",
	"claude --help":            "claude-2.1.296-help.txt",
	"codex --help":             "codex-0.160.1-help.txt",
	"codex exec --help":        "codex-0.160.1-exec-help.txt",
	"codex exec resume --help": "codex-0.160.1-resume-help.txt",
}

// Ready is the line a stub shows once it takes input.
func Ready(name string) string { return name + " stub ready" }

// Reply is the line a stub answers input with.
func Reply(name, line string) string { return name + " stub received: " + line }

// Pasted is the line the agy stub answers a text of several lines with: what it
// received, by count and both ends.
func Pasted(name, text string) string {
	lines := strings.Split(text, "\n")
	return fmt.Sprintf("%s stub received %d lines from %q to %q", name, len(lines), lines[0], lines[len(lines)-1])
}

// Dispatch runs the stub and exits when the process was started as one:
// binary -e2e-stub NAME FIXTURES [ARGS...]. It returns otherwise.
func Dispatch() {
	if len(os.Args) < 4 || os.Args[1] != Flag {
		return
	}
	fixtures := os.Args[3]
	os.Exit(run(os.Args[2], func(file string) ([]byte, error) {
		return os.ReadFile(filepath.Join(fixtures, "driver-options", file))
	}, os.Args[4:], os.Stdin, os.Stdout))
}

// Standalone runs the stub a program of its own is, named as it was started,
// with help as the help text of its CLI. It is the form a container runs.
func Standalone(help []byte) int {
	return run(filepath.Base(os.Args[0]), func(string) ([]byte, error) { return help, nil }, os.Args[1:], os.Stdin, os.Stdout)
}

// HelpFile names the captured help text of the CLI name among the driver
// fixtures.
func HelpFile(name string) string { return helps[name+" --help"] }

func run(name string, read func(string) ([]byte, error), args []string, in io.Reader, out io.Writer) int {
	command := strings.Join(args, " ")
	if command == "--version" {
		fmt.Fprintln(out, versions[name])
		return 0
	}
	if file, ok := helps[name+" "+command]; ok {
		text, err := read(file)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		_, _ = out.Write(text)
		return 0
	}
	switch name + " " + command {
	case "claude auth status":
		fmt.Fprintln(out, `{"loggedIn":true,"authMethod":"fixture"}`)
		return 0
	case "codex login status":
		fmt.Fprintln(out, "Logged in")
		return 0
	}
	if name == "agy" {
		return newAgy(args, out).run(in)
	}
	fmt.Fprintln(out, Ready(name))
	fmt.Fprint(out, "> ")
	lines := bufio.NewScanner(in)
	for lines.Scan() {
		line := strings.TrimSpace(lines.Text())
		if line == "/exit" {
			return 0
		}
		fmt.Fprintln(out, Reply(name, line))
		fmt.Fprint(out, "> ")
	}
	return 0
}
