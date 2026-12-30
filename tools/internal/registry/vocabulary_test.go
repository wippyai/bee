package registry

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// bee/drivers carries its value and record foundations inside its own tree;
// they are walked like the root so they too stay clear of implementation.
var foundations = map[string][]string{"bee.drivers": {"bee.drivers.values", "bee.drivers.records"}}

// Root vocabulary has no implementation dependencies in its owner tree.
func TestRootTypeDependencyClosure(t *testing.T) {
	entries := byID(t, Sources...)
	for _, owner := range []string{"bee.harness", "bee.drivers"} {
		pending, seen := []string{owner + ":types"}, map[string]bool{}
		for len(pending) > 0 {
			identity := pending[len(pending)-1]
			pending = pending[:len(pending)-1]
			if seen[identity] {
				continue
			}
			seen[identity] = true
			entry, known := entries[identity]
			if !known {
				t.Fatal("absent:", identity)
			}
			imports := Object(entry.Data, "imports")
			for _, alias := range imports.Keys() {
				target := Text(imports, alias)
				namespace, _, _ := strings.Cut(target, ":")
				foundation := slices.Contains(foundations[owner], namespace)
				if !foundation && strings.HasPrefix(target, owner+".") {
					t.Error(identity, "depends on", target)
				}
				if foundation || strings.HasPrefix(target, owner+":") {
					pending = append(pending, target)
				}
			}
		}
	}
}

var (
	installEntry = regexp.MustCompile(`bee\.gov(?:\.[a-z]+)*:[a-z_]+`)
	placeholder  = regexp.MustCompile(`^[a-z_]*\.<`)
)

func TestThePagesAppsAreWrittenFromNameInstallEntriesThatExist(t *testing.T) {
	entries := byID(t, "src")
	pages, err := filepath.Glob(filepath.Join(root, "src/corpus/docs/*.md"))
	if err != nil || len(pages) == 0 {
		t.Fatal("no corpus pages", err)
	}
	pages = append(pages, filepath.Join(root, "src/corpus/component/capability.md"))
	named := 0
	for _, page := range pages {
		data, err := os.ReadFile(page)
		if err != nil {
			t.Fatal(err)
		}
		content := string(data)
		for _, match := range installEntry.FindAllStringIndex(content, -1) {
			before, after := content[:match[0]], content[match[1]:]
			if before != "" && isWordByte(before[len(before)-1]) || placeholder.MatchString(after) {
				continue
			}
			named++
			if _, known := entries[content[match[0]:match[1]]]; !known {
				t.Error(filepath.Base(page), "names the absent entry", content[match[0]:match[1]])
			}
		}
	}
	if named == 0 {
		t.Fatal("the pages name no install entry")
	}
}

func isWordByte(c byte) bool {
	return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}
