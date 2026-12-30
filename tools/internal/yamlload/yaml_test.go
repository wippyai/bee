package yamlload

import (
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

func TestPlainScalarsResolveByYAML11(t *testing.T) {
	value, err := Load([]byte("a: yes\nb: 'yes'\nc: 7\nd: 1.50\ne: ~\nf: 1e5\ng: |\n  on\n"))
	if err != nil {
		t.Fatal(err)
	}
	want := `{"a": true, "b": "yes", "c": 7, "d": 1.5, "e": null, "f": "1e5", "g": "on\n"}`
	if got := pyjson.Dump(value, pyjson.Format{}); got != want {
		t.Fatal(got)
	}
	for _, text := range []string{"a: 010", "a: 2026-01-02", "a: 0x10", "<<: {}"} {
		if _, err := Load([]byte(text)); err == nil {
			t.Error("resolves", text)
		}
	}
}
