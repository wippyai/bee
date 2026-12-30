package pytext

import (
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func TestLinesSplitAtEveryBoundary(t *testing.T) {
	got := Lines("a\r\nb\rc\fd\u2028e\n\nf", false)
	if !slices.Equal(got, []string{"a", "b", "c", "d", "e", "", "f"}) {
		t.Fatalf("%q", got)
	}
	if got := Lines("a\r\nb\n", true); !slices.Equal(got, []string{"a\r\n", "b\n"}) {
		t.Fatalf("%q", got)
	}
}

func TestDecodeReplacesMaximalSubparts(t *testing.T) {
	for input, want := range map[string]string{
		"a\xffb": "a\ufffdb", "\xe2\x82x": "\ufffdx", "\xed\xa0\x80": "\ufffd\ufffd\ufffd",
		"\xf0\x80\x80": "\ufffd\ufffd\ufffd", "ok \u20ac": "ok \u20ac",
	} {
		if got := Decode([]byte(input)); got != want {
			t.Errorf("Decode(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestReadTextRequiresUTF8AndUnifiesLineEnds(t *testing.T) {
	path := filepath.Join(t.TempDir(), "file")
	os.WriteFile(path, []byte("a\r\nb\r"), 0o644)
	if text, err := ReadText(path); err != nil || text != "a\nb\n" {
		t.Fatalf("%q %v", text, err)
	}
	os.WriteFile(path, []byte{0xff}, 0o644)
	if _, err := ReadText(path); err == nil {
		t.Fatal("ill-formed text is read")
	}
}
