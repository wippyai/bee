// SPDX-License-Identifier: MIT

// Package registry reads the declarations of the repository's registry entries
// for the checks its tests make.
package registry

import (
	"fmt"
	"os"
	"path/filepath"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// Sources are the trees that declare the product's entries.
var Sources = []string{"src", "drivers/src"}

// Entry is one declared registry entry.
type Entry struct {
	ID   string
	Kind string
	Data *pyjson.Object
}

// Entries reads every entry declared below the given trees of the repository.
func Entries(root string, trees ...string) ([]Entry, error) {
	var entries []Entry
	for _, tree := range trees {
		files, err := fsutil.Files(filepath.Join(root, tree))
		if err != nil {
			return nil, err
		}
		for _, file := range files {
			if filepath.Base(file) != "_index.yaml" {
				continue
			}
			data, err := os.ReadFile(file)
			if err != nil {
				return nil, err
			}
			value, err := yamlload.Load(data)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", file, err)
			}
			document, _ := value.(*pyjson.Object)
			namespace, _ := document.Get("namespace")
			declared, _ := document.Get("entries")
			list, ok := declared.([]any)
			if !ok {
				return nil, fmt.Errorf("%s declares no entries", file)
			}
			for _, item := range list {
				entry, ok := item.(*pyjson.Object)
				if !ok {
					return nil, fmt.Errorf("%s holds a non-object entry", file)
				}
				name, _ := entry.Get("name")
				kind, _ := entry.Get("kind")
				text, _ := kind.(string)
				entries = append(entries, Entry{fmt.Sprintf("%v:%v", namespace, name), text, entry})
			}
		}
	}
	return entries, nil
}

// Object returns a member that is an object, or nil.
func Object(parent *pyjson.Object, key string) *pyjson.Object {
	value, _ := parent.Get(key)
	object, _ := value.(*pyjson.Object)
	return object
}

// List returns a member that is a list, or nil.
func List(parent *pyjson.Object, key string) []any {
	value, _ := parent.Get(key)
	list, _ := value.([]any)
	return list
}

// Text returns a member that is a string, or the empty string.
func Text(parent *pyjson.Object, key string) string {
	value, _ := parent.Get(key)
	text, _ := value.(string)
	return text
}
