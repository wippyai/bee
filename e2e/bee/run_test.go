package bee

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/wippyai/bee/e2e/stub"
)

func TestRunIsIsolated(t *testing.T) {
	t.Setenv("ANTHROPIC_API_KEY", "not-for-the-run")
	r, err := NewRun(t.TempDir(), "self", "/bin/true")
	if err != nil {
		t.Fatal(err)
	}
	env := strings.Join(r.Env(), "\n")
	if strings.Contains(env, "ANTHROPIC_API_KEY") {
		t.Error("the run inherits the environment")
	}
	for _, name := range []string{"HOME", "TMPDIR", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "GIT_CONFIG_GLOBAL"} {
		if !strings.Contains(env, name+"="+r.Dir+string(filepath.Separator)) {
			t.Errorf("%s is outside the run", name)
		}
	}
	for _, name := range agentCLIs {
		path, found := r.Resolve(name)
		if found && filepath.Dir(path) != r.BinDir {
			t.Errorf("%s resolves to %s", name, path)
		}
	}
	for _, name := range stub.Names {
		if _, found := r.Resolve(name); !found {
			t.Errorf("no stub for %s", name)
		}
	}
	if err := os.Remove(filepath.Join(r.BinDir, "codex")); err != nil {
		t.Fatal(err)
	}
	if err := r.checkCLIs(); err == nil {
		t.Error("a run without a stub is accepted")
	}
	if _, err := os.Stat(filepath.Join(r.Project, ".git")); err != nil {
		t.Error("the project is not a repository")
	}
}

func TestLeftoversFindTheProcessesOfTheRun(t *testing.T) {
	r, err := NewRun(t.TempDir(), "self", "/bin/true")
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("/bin/cat")
	cmd.Dir, cmd.Env = r.Project, r.Env()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	list, err := r.Processes()
	if err != nil || len(list) != 1 || list[0].Pid != cmd.Process.Pid {
		t.Fatalf("processes %v %v", list, err)
	}
	short, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if stayed, err := r.Leftovers(short); err != nil || len(stayed) != 1 {
		t.Fatalf("a running process is not left over: %v %v", stayed, err)
	}
	stdin.Close()
	ctx, done := context.WithTimeout(context.Background(), 10*time.Second)
	defer done()
	if stayed, err := r.Leftovers(ctx); err != nil || len(stayed) != 0 {
		t.Fatalf("after the exit: %v %v", stayed, err)
	}
	if err := cmd.Wait(); err != nil {
		t.Fatal(err)
	}
}
