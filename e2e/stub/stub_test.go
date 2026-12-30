package stub

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestStubAnswersProbesAndLines(t *testing.T) {
	fixtures := filepath.Join("..", "..", "tests", "fixtures")
	answer := func(name, input string, args ...string) string {
		var out bytes.Buffer
		if code := run(name, help(fixtures), args, strings.NewReader(input), &out); code != 0 {
			t.Fatalf("%s %v: exit %d", name, args, code)
		}
		return out.String()
	}
	for _, name := range Names {
		if answer(name, "", "--version") == "" || !strings.Contains(answer(name, "", "--help"), "--") {
			t.Errorf("%s answers no probe", name)
		}
		got := answer(name, "hello\n/exit\nlater\n")
		if !strings.Contains(got, Ready(name)) || !strings.Contains(got, Reply(name, "hello")) || strings.Contains(got, "later") {
			t.Errorf("%s window: %q", name, got)
		}
	}
}

func help(fixtures string) func(string) ([]byte, error) {
	return func(file string) ([]byte, error) { return os.ReadFile(filepath.Join(fixtures, "driver-options", file)) }
}
