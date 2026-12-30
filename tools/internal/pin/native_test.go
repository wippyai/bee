package pin

import (
	"io"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func TestNativeWritesTheCommitPseudoVersion(t *testing.T) {
	inTree(t, map[string]string{manifestFile: `{"native":[{"module":"m","version":"old"},{"module":"m","version":"older"}]}`})
	for _, args := range [][]string{{"init", "-q"}, {"add", "."},
		{"-c", "user.name=t", "-c", "user.email=t@example.org", "commit", "-qm", "c"}} {
		command := exec.Command("git", args...)
		command.Env = append(os.Environ(), "GIT_COMMITTER_DATE=2026-03-04T05:06:07+02:00")
		if out, err := command.CombinedOutput(); err != nil {
			t.Fatalf("%s", out)
		}
	}
	head, err := git(os.Environ(), "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	if err := Native([]string{head[:7]}); err != nil {
		t.Fatal(err)
	}
	version := "v0.0.0-20260304030607-" + head[:12]
	got := content(t, manifestFile)
	if len(regexp.MustCompile(`"version": "`+version+`"`).FindAllString(got, -1)) != 2 || strings.HasSuffix(got, "\n") {
		t.Fatalf("%q", got)
	}
}

func TestNativeRefusesAnythingButACommit(t *testing.T) {
	for _, args := range [][]string{nil, {"abc"}, {"HEAD"}} {
		if code := cli.Status(Native(args), io.Discard); code != 2 {
			t.Errorf("%v: status %d", args, code)
		}
	}
}
