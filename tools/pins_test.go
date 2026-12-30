// Package tools_test keeps the module's shared pins equal to the native host's.
package tools_test

import (
	"os"
	"regexp"
	"testing"
)

func version(t *testing.T, file, module string) string {
	t.Helper()
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	found := regexp.MustCompile(`(?m)^(?:require)?\s*` + regexp.QuoteMeta(module) + ` (\S+)`).FindSubmatch(data)
	if found == nil {
		t.Fatal(file, "does not require", module)
	}
	return string(found[1])
}

// Hygiene parses Lua comments, and the pack snapshot reads packs, with the
// product's own parser and runtime.
func TestSharedModulesMatchTheNativeHost(t *testing.T) {
	for _, module := range []string{"github.com/wippyai/go-lua", "github.com/wippyai/runtime", "github.com/wippyai/wapp",
		"github.com/rqlite/go-sqlite3"} {
		if own, native := version(t, "go.mod", module), version(t, "../native/go.mod", module); own != native {
			t.Errorf("%s: tools requires %s, native %s", module, own, native)
		}
	}
}
