package pin

import (
	"io"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func TestReleaseVersionStampsTheModuleAndItsPack(t *testing.T) {
	inTree(t, map[string]string{
		applicationFile: "name: bee\r\nversion: 0.2.0-dev\nother:\n  version: kept\n",
		manifestFile:    `{"application":{"packs":[{"module":"bee/bee","version":"0.2.0-dev"},{"module":"bee/drivers","version":"1"}]}}`,
	})
	if err := ReleaseVersion([]string{"1.2.3"}); err != nil {
		t.Fatal(err)
	}
	if got := content(t, applicationFile); got != "name: bee\nversion: 1.2.3\nother:\n  version: kept\n" {
		t.Fatalf("%q", got)
	}
	want := "{\n  \"application\": {\n    \"packs\": [\n      {\n        \"module\": \"bee/bee\",\n        \"version\": \"1.2.3\"\n      },\n" +
		"      {\n        \"module\": \"bee/drivers\",\n        \"version\": \"1\"\n      }\n    ]\n  }\n}\n"
	if got := content(t, manifestFile); got != want {
		t.Fatalf("%q", got)
	}
}

func TestReleaseVersionRefusals(t *testing.T) {
	if code := cli.Status(ReleaseVersion([]string{"v1.0.0"}), io.Discard); code != 2 {
		t.Error("usage status", code)
	}
	inTree(t, map[string]string{applicationFile: "name: bee\n", manifestFile: "{}"})
	if err := ReleaseVersion([]string{"1.0.0"}); err == nil || err.Error() != "wippy.yaml declares no version" {
		t.Error(err)
	}
	inTree(t, map[string]string{applicationFile: "version: 0\n", manifestFile: `{"application":{"packs":[]}}`})
	if err := ReleaseVersion([]string{"1.0.0"}); err == nil || err.Error() != "wippy.build.json has no single bee/bee pack" {
		t.Error(err)
	}
}

func TestARefusedReleaseVersionWritesNothing(t *testing.T) {
	for _, files := range []map[string]string{
		{applicationFile: "version: 0.2.0-dev\n", manifestFile: `{"application":{"packs":[]}}`},
		{applicationFile: "version: 0.2.0-dev\n", manifestFile: `{"application":`},
		{applicationFile: "name: bee\n", manifestFile: `{"application":{"packs":[{"module":"bee/bee"}]}}`},
	} {
		inTree(t, files)
		if ReleaseVersion([]string{"1.0.0"}) == nil {
			t.Fatal("accepted", files)
		}
		for name, want := range files {
			if got := content(t, name); got != want {
				t.Errorf("%s changes: %q", name, got)
			}
		}
	}
}
