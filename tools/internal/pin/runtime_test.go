package pin

import (
	"io"
	"os"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func inTree(t *testing.T, files map[string]string) {
	t.Helper()
	t.Chdir(t.TempDir())
	for name, content := range files {
		if err := os.WriteFile(name, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func content(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestRuntimeWritesOnlyTheRuntimeVersion(t *testing.T) {
	inTree(t, map[string]string{manifestFile: "{\n  \"runtime\": {\n    \"version\": \"old\",\n    \"go\": \"1.27.5\"\n  }\n}\n"})
	commit := strings.Repeat("a1", 20)
	if err := Runtime([]string{commit}); err != nil {
		t.Fatal(err)
	}
	want := "{\n  \"runtime\": {\n    \"version\": \"" + commit + "\",\n    \"go\": \"1.27.5\"\n  }\n}\n"
	if got := content(t, manifestFile); got != want {
		t.Fatalf("%q", got)
	}
}

func TestRuntimeRefusesAnythingButAFullCommit(t *testing.T) {
	for _, args := range [][]string{nil, {"abc"}, {strings.Repeat("A", 40)}, {strings.Repeat("a", 40), "x"}} {
		if code := cli.Status(Runtime(args), io.Discard); code != 2 {
			t.Errorf("%v: status %d", args, code)
		}
	}
}
