//go:build linux

package runner

import (
	"bytes"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/wippyai/bee/tools/internal/cli"
)

// TestMain lets the test binary stand in for the guard it tests.
func TestMain(m *testing.M) {
	if os.Getenv("BEE_GUARD_UNDER_TEST") != "" {
		os.Exit(cli.Status(Guard(os.Args[1:]), os.Stderr))
	}
	os.Exit(m.Run())
}

func rows() map[int]processRow {
	return map[int]processRow{
		2: {parent: 1, start: "10", name: "wippy"}, 3: {parent: 2, start: "11", name: "child"},
		4: {parent: 1, start: "12", name: "orphan"}, 5: {parent: 99, start: "13", name: "other-shard"}}
}

func TestDescendantsIncludeOrphansAdoptedByTheShard(t *testing.T) {
	if got := descendants(rows(), 1).Keys(); !slices.Equal(got, []string{"os:2:10", "os:3:11", "os:4:12"}) {
		t.Fatal(got)
	}
	if got := descendants(rows(), 1, 2).Keys(); !slices.Equal(got, []string{"os:4:12"}) {
		t.Fatal(got)
	}
}

func guarded(t *testing.T, script string) (int, string) {
	t.Helper()
	directory := t.TempDir()
	os.Mkdir(directory+"/.wippy", 0o755)
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	command := exec.Command(self, "run", "sh", "-c", script)
	command.Dir = directory
	command.Env = append(os.Environ(), "BEE_GUARD_UNDER_TEST=1")
	var output bytes.Buffer
	command.Stdout, command.Stderr = &output, &output
	code, err := exitCode(command.Run())
	if err != nil {
		t.Fatal(err)
	}
	return code, output.String()
}

func TestGuardReportsAndJoinsARealAdoptedOrphan(t *testing.T) {
	// The background sleeper outlives the shell and holds no output pipe.
	code, output := guarded(t, "sleep 300 >/dev/null 2>&1 & exit 0")
	if code != 1 || !strings.Contains(output, "Shard OS process leaks:") || !strings.Contains(output, "OS sleep") {
		t.Fatal(code, output)
	}
}

func TestGuardPreservesTheCommandFailureStatus(t *testing.T) {
	if code, output := guarded(t, "exit 7"); code != 7 {
		t.Fatal(code, output)
	}
}

func identified(found []string, pid int) bool {
	return slices.ContainsFunc(found, func(identity string) bool { return strings.Split(identity, ":")[1] == strconv.Itoa(pid) })
}

func TestSnapshotFindsChildrenCreatedByAnotherThread(t *testing.T) {
	started, release, done := make(chan *exec.Cmd), make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		child := exec.Command("sleep", "300")
		if err := child.Start(); err != nil {
			t.Error(err)
		}
		started <- child
		<-release
	}()
	child := <-started
	defer func() {
		child.Process.Kill()
		child.Wait()
		close(release)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Error("the spawning thread stays")
		}
	}()
	observed, err := snapshot(os.Getpid())
	if err != nil || !identified(observed.Keys(), child.Process.Pid) {
		t.Fatal(observed.Keys(), err)
	}
	excluded, err := snapshot(os.Getpid(), child.Process.Pid)
	if err != nil || identified(excluded.Keys(), child.Process.Pid) {
		t.Fatal(excluded.Keys(), err)
	}
}

func TestProcessIdentityDistinguishesPidReuse(t *testing.T) {
	table := map[int]processRow{2: {parent: 1, start: "10", name: "child"}}
	before := descendants(table, 1).Keys()
	table[2] = processRow{parent: 1, start: "20", name: "child"}
	if slices.Equal(before, descendants(table, 1).Keys()) {
		t.Fatal(before)
	}
}
