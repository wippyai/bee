package pin

import (
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

func TestPinsLocalCommitsOverTheReleaseManifest(t *testing.T) {
	release := pyjson.O(
		"runtime", pyjson.O("module", "github.com/wippyai/runtime", "version", "released"),
		"application", pyjson.O("packs", []any{pyjson.O("module", "bee/bee", "sha256", "released-pack")}),
		"native", []any{pyjson.O("module", nativeModule, "version", "released"), pyjson.O("module", "other", "version", "released")})
	before := pyjson.Dump(release, pyjson.Format{})
	manifest, err := pinned(release, "runtime-head", "native-head")
	if err != nil {
		t.Fatal(err)
	}
	want := pyjson.O(
		"runtime", pyjson.O("module", "github.com/wippyai/runtime", "version", "runtime-head"),
		"application", pyjson.O("packs", []any{pyjson.O("module", "bee/bee", "sha256", "released-pack")}),
		"native", []any{pyjson.O("module", nativeModule, "version", "native-head"), pyjson.O("module", "other", "version", "released")})
	if !pyjson.Equal(manifest, want) || pyjson.Dump(release, pyjson.Format{}) != before {
		t.Fatal(pyjson.Dump(manifest, pyjson.Format{}))
	}
}
