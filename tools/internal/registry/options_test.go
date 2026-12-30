package registry

import (
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

var permissionCases = []struct {
	driver, option string
	value          any
	capture, flag  string
}{
	{"claude", "permission_mode", "bypassPermissions", "claude-2.1.296-help.txt", "--permission-mode"},
	{"claude", "permission_bypass", true, "claude-2.1.296-help.txt", "--dangerously-skip-permissions"},
	{"codex", "dangerously_bypass_approvals_and_sandbox", true, "codex-0.160.1-help.txt", "--dangerously-bypass-approvals-and-sandbox"},
	{"agy", "dangerously_skip_permissions", true, "agy-1.3.5-help.txt", "--dangerously-skip-permissions"},
	{"grok", "permission_mode", "bypassPermissions", "grok-1.0.30-help.txt", "--permission-mode"},
	{"opencode", "auto", true, "opencode-1.18.32-help.txt", "--auto"},
	{"opencode", "auto", true, "opencode-1.18.32-run-help.txt", "--auto"},
	{"muse", "yolo", true, "muse-1.4.8-help.txt", "--yolo"},
	{"muse", "yolo", true, "muse-1.4.8-exec-help.txt", "--yolo"},
}

// Permission controls are backed by captured installed CLI help.
func TestFullPermissionMappingsHaveHelpEvidenceAndPersonConsent(t *testing.T) {
	for _, c := range permissionCases {
		name := c.driver + " " + c.option + " " + c.capture
		entries, err := Entries(root, "drivers/src/"+c.driver+"/descriptor")
		if err != nil {
			t.Fatal(err)
		}
		at := slices.IndexFunc(entries, func(e Entry) bool { return strings.HasSuffix(e.ID, ":cli") })
		if at < 0 {
			t.Fatal(name, "declares no cli descriptor")
		}
		field := Object(Object(Object(Object(entries[at].Data, "data"), "options"), "fields"), c.option)
		capture, err := os.ReadFile(filepath.Join(root, "tests/fixtures/driver-options", c.capture))
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(capture), c.flag) {
			t.Error(name, "the help lacks", c.flag)
		}
		if Text(field, "security_class") != "host-ceiling" {
			t.Error(name, "security class")
		}
		if !slices.ContainsFunc(List(field, "person_values"), func(v any) bool { return pyjson.Equal(v, c.value) }) {
			t.Error(name, "person values")
		}
		if Text(Object(Object(field, "support"), "help_probe"), "flag") != c.flag {
			t.Error(name, "help probe")
		}
	}
}

func TestEveryShippedDriverWithAFullPermissionOptionHasACase(t *testing.T) {
	shipped, err := filepath.Glob(filepath.Join(root, "src/driver/*/descriptor/_index.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	ceiling := map[string]bool{}
	for _, path := range shipped {
		driver := filepath.Base(filepath.Dir(filepath.Dir(path)))
		data, err := os.ReadFile(filepath.Join(root, "drivers/src", driver, "descriptor/_index.yaml"))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(data), "person_values") {
			ceiling[driver] = true
		}
	}
	covered := map[string]bool{}
	for _, c := range permissionCases {
		covered[c.driver] = true
	}
	if !maps.Equal(covered, ceiling) {
		t.Error(slices.Sorted(maps.Keys(covered)), slices.Sorted(maps.Keys(ceiling)))
	}
}
