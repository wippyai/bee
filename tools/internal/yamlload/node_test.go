package yamlload

import (
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

func rewritten(t *testing.T, data []byte) []byte {
	t.Helper()
	document, err := Parse(data)
	if err != nil {
		t.Fatal(err)
	}
	out, err := Marshal(document)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func values(t *testing.T, data []byte) any {
	t.Helper()
	value, err := Load(data)
	if err != nil {
		t.Fatal(err)
	}
	return value
}

func TestAliasesExpandSoThatEditingTheAnchoredEntryKeepsTheOthers(t *testing.T) {
	document, err := Parse([]byte("entries:\n- {name: a, modules: &shared [time]}\n- {name: b, modules: *shared}\n"))
	if err != nil {
		t.Fatal(err)
	}
	Set(Items(Get(document, "entries"))[0], "modules", []string{"json"})
	data, err := Marshal(document)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"entries": [{"name": "a", "modules": ["json"]}, {"name": "b", "modules": ["time"]}]}`
	if got := pyjson.Dump(values(t, data), pyjson.Format{}); got != want {
		t.Fatal(got)
	}
}

// The runners rewrite index files, so a rewrite keeps every declared value.
func TestRewritingEveryIndexOfTheRepositoryKeepsItsValues(t *testing.T) {
	listing := exec.Command("git", "ls-files", "-z", "*_index.yaml")
	listing.Dir = "../../.."
	out, err := listing.Output()
	if err != nil {
		t.Fatal(err)
	}
	files := strings.Split(strings.TrimRight(string(out), "\x00"), "\x00")
	for _, name := range files {
		data, err := os.ReadFile("../../../" + name)
		if err != nil {
			t.Fatal(err)
		}
		if !pyjson.Equal(values(t, data), values(t, rewritten(t, data))) {
			t.Error("a rewrite changes", name)
		}
	}
	if len(files) < 100 {
		t.Fatal(len(files))
	}
}
