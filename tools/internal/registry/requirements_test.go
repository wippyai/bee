package registry

import (
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

const root = "../../.."

func byID(t *testing.T, trees ...string) map[string]Entry {
	t.Helper()
	entries, err := Entries(root, trees...)
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]Entry{}
	for _, entry := range entries {
		found[entry.ID] = entry
	}
	return found
}

// The release seed selects a cached module by its declared imports.
func TestRequirementsInjectOnlyImportsTheirEntriesDeclare(t *testing.T) {
	entries := byID(t, "src")
	for name, entry := range entries {
		if entry.Kind != "ns.requirement" {
			continue
		}
		for _, item := range List(entry.Data, "targets") {
			target := item.(*pyjson.Object)
			path, injected := Text(target, "path"), Text(target, "entry")
			receiver, known := entries[injected]
			if !strings.HasPrefix(path, ".imports.") || !known {
				continue
			}
			if _, declared := Object(receiver.Data, "imports").Get(strings.Split(path, ".")[2]); !declared {
				t.Errorf("%s -> %s%s", name, injected, path)
			}
		}
	}
}
