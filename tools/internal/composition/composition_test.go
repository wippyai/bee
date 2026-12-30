package composition

import (
	"bytes"
	"compress/gzip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func write(t *testing.T, root, name string, content []byte) {
	t.Helper()
	path := filepath.Join(root, name)
	os.MkdirAll(filepath.Dir(path), 0o755)
	if err := os.WriteFile(path, content, 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestComposeBuildsTheWorkspaceAfresh(t *testing.T) {
	root := t.TempDir()
	for _, source := range Copies {
		if source.Source == "wippy.yaml" {
			write(t, root, source.Source, []byte("name: bee\n"))
		} else {
			write(t, root, source.Source+"/file.lua", []byte("return 1\n"))
		}
	}
	write(t, root, Host, []byte("namespace: bee.harness.host\nentries:\n- name: environment\n  data:\n    values:\n      claude: absent\n"))
	var packed bytes.Buffer
	compressor := gzip.NewWriter(&packed)
	compressor.Write([]byte("encoded"))
	compressor.Close()
	for _, snapshot := range Snapshots {
		write(t, root, snapshot.Path, packed.Bytes())
	}
	os.MkdirAll(filepath.Join(root, "tests/lua/hub"), 0o755)
	write(t, root, "tests/.wippy/composition/stale", nil)
	if err := Compose(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, "tests/.wippy/composition/stale")); err == nil {
		t.Error("a stale file survives")
	}
	for name, want := range map[string]string{
		"tests/lua/hub/root_pack_data.lua":                      "return {encoded = [====[encoded]====]}\n",
		"tests/.wippy/composition/src/test_memory/file.lua":     "return 1\n",
		"tests/.wippy/composition-drivers/file.lua":             "return 1\n",
		"tests/.wippy/composition/src/harness/host/_index.yaml": "claude: " + filepath.Join(root, "tests/fixtures/harness/bin/claude"),
	} {
		data, err := os.ReadFile(filepath.Join(root, name))
		if err != nil || !strings.Contains(string(data), want) {
			t.Error(name, string(data), err)
		}
	}
}
