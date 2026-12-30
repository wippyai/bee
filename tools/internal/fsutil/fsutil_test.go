package fsutil

import (
	"os"
	"path/filepath"
	"testing"
)

func TestCopyTreeFollowsLinksAndKeepsModes(t *testing.T) {
	root := t.TempDir()
	source := filepath.Join(root, "source")
	os.MkdirAll(filepath.Join(source, "inner"), 0o755)
	os.WriteFile(filepath.Join(source, "inner/tool"), []byte("#!"), 0o755)
	os.Symlink("inner/tool", filepath.Join(source, "link"))
	target := filepath.Join(root, "out/target")
	if err := CopyTree(source, target, CopyFile); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"inner/tool", "link"} {
		info, err := os.Lstat(filepath.Join(target, name))
		if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o755 {
			t.Fatal(name, info, err)
		}
	}
	if CopyTree(source, target, CopyFile) == nil {
		t.Fatal("an existing destination is replaced")
	}
	if err := Merge(source, target); err != nil {
		t.Fatal(err)
	}
	found, err := Files(target)
	if err != nil || len(found) != 2 {
		t.Fatal(found, err)
	}
	if missing, err := Files(filepath.Join(root, "absent")); err != nil || len(missing) != 0 {
		t.Fatal(missing, err)
	}
}
