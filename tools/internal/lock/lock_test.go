package lock

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func TestParseLeavesCommandArgumentsUntouched(t *testing.T) {
	r, err := parse([]string{"--cwd", "tests", "shared", "file", "wippy", "lint", "--cwd", "x"})
	if err != nil || r.cwd != "tests" || r.mode != "shared" || r.path != "file" ||
		!slices.Equal(r.command, []string{"wippy", "lint", "--cwd", "x"}) {
		t.Fatal(r, err)
	}
	for _, args := range [][]string{nil, {"shared"}, {"shared", "file"}, {"other", "file", "true"}, {"--bad", "shared", "file", "true"}} {
		if code := cli.Status(Command(args), io.Discard); code != 2 {
			t.Errorf("%v: status %d", args, code)
		}
	}
}

func TestCommandHoldsTheLockInTheDirectoryAndKeepsItsStatus(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, "composition.lock")
	err := Command([]string{"--cwd", directory, "exclusive", path, "sh", "-c",
		"pwd > where; flock --nonblock --shared composition.lock true && exit 1; exit 7"})
	if code := cli.Status(err, io.Discard); code != 7 {
		t.Fatal(code, err)
	}
	if _, err := os.Stat(filepath.Join(directory, "where")); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal("the lock outlives the command:", err)
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	if code := cli.Status(Command([]string{"shared", path, "sh", "-c", "kill -TERM $$"}), io.Discard); code != 241 {
		t.Fatal(code)
	}
}
