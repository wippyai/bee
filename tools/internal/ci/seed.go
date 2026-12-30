// SPDX-License-Identifier: MIT

// Current application entries of the reusable Lua cache are selected for embedding.

package ci

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

var luaKinds = []string{"library.lua", "function.lua", "process.lua", "workflow.lua"}

// hardLink links a cache file into a staging tree.
var hardLink = os.Link

func linkOrCopy(source, destination string) error {
	err := hardLink(source, destination)
	if errors.Is(err, syscall.EXDEV) {
		return fsutil.CopyFile(source, destination)
	}
	return err
}

func loadEntries(cache string) (map[string]*pyjson.Object, error) {
	directory := filepath.Join(cache, "v1/entries")
	entries := map[string]*pyjson.Object{}
	listing, err := os.ReadDir(directory)
	if info, statError := os.Stat(directory); statError != nil || !info.IsDir() {
		return entries, nil
	}
	if err != nil {
		return nil, err
	}
	for _, item := range listing {
		data, err := os.ReadFile(filepath.Join(directory, item.Name(), "meta.json"))
		if err != nil {
			continue
		}
		value, err := pyjson.Decode(data)
		if err != nil {
			continue
		}
		if meta, ok := value.(*pyjson.Object); ok {
			entries[item.Name()] = meta
		}
	}
	return entries, nil
}

type source struct {
	hash    string
	imports map[string]string
}

// sourceMetadata identifies an entry's compiled content. File sources resolve
// beside directory.
func sourceMetadata(entry *pyjson.Object, directory string) (source, error) {
	text := textField(entry, "source")
	if name, file := strings.CutPrefix(text, "file://"); file {
		data, err := os.ReadFile(filepath.Join(directory, name))
		if err != nil {
			return source{}, err
		}
		text = string(data)
	}
	method := ""
	if textField(entry, "kind") != "library.lua" {
		method = textField(entry, "method")
	}
	imports := map[string]string{}
	declared, _ := field(entry, "imports").(*pyjson.Object)
	for _, name := range declared.Keys() {
		imports[name] = textField(declared, name)
	}
	modules, _ := field(entry, "modules").([]any)
	for _, module := range modules {
		name := fmt.Sprint(module)
		imports[name] = ":" + name
	}
	return source{fmt.Sprintf("%x", sha256.Sum256([]byte(text+method))), imports}, nil
}

func applicationSources(root string, directories []string) (map[string]source, error) {
	if directories == nil {
		directories = []string{filepath.Join(root, "src")}
	}
	sources := map[string]source{}
	for _, directory := range directories {
		files, err := fsutil.Files(directory)
		if err != nil {
			return nil, err
		}
		for _, index := range files {
			if filepath.Base(index) != "_index.yaml" {
				continue
			}
			data, err := os.ReadFile(index)
			if err != nil {
				return nil, err
			}
			value, err := yamlload.Load(data)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", index, err)
			}
			entries, _ := field(value, "entries").([]any)
			for _, item := range entries {
				entry, ok := item.(*pyjson.Object)
				if !ok || !slices.Contains(luaKinds, textField(entry, "kind")) {
					continue
				}
				metadata, err := sourceMetadata(entry, filepath.Dir(index))
				if err != nil {
					return nil, err
				}
				sources[textField(value, "namespace")+":"+textField(entry, "name")] = metadata
			}
		}
	}
	return sources, nil
}

// selection is the sources of one workspace and the entries its registry lists.
type selection struct {
	sources map[string]source
	ids     map[string]bool
}

func dependencies(meta *pyjson.Object) []any {
	list, _ := field(meta, "deps").([]any)
	return list
}

var fingerprints = []string{"compile_fingerprint", "typecheck_fingerprint"}

// selectEntries keeps the cache entries that compile the current sources and
// whose whole dependency closure is kept.
func selectEntries(entries map[string]*pyjson.Object, chosen selection) map[string]*pyjson.Object {
	compatible := func(meta *pyjson.Object) bool {
		current, known := chosen.sources[textField(meta, "entry_id")]
		if !known || textField(meta, "source_hash") != current.hash {
			return false
		}
		imports := map[string]string{}
		for _, dep := range dependencies(meta) {
			imports[textField(dep, "alias")] = textField(dep, "id")
		}
		if len(imports) != len(current.imports) {
			return false
		}
		for alias, id := range imports {
			if current.imports[alias] != id {
				return false
			}
		}
		return true
	}
	candidates := map[string]*pyjson.Object{}
	for key, meta := range entries {
		if chosen.ids[textField(meta, "entry_id")] && compatible(meta) {
			candidates[key] = meta
		}
	}
	for {
		present := map[string]bool{}
		for _, meta := range candidates {
			for _, stage := range fingerprints {
				if value := textField(meta, stage); value != "" {
					present[value] = true
				}
			}
		}
		valid := map[string]*pyjson.Object{}
		for key, meta := range candidates {
			satisfied := !slices.ContainsFunc(dependencies(meta), func(dep any) bool {
				if strings.HasPrefix(textField(dep, "id"), ":") {
					return false
				}
				value := textField(dep, "compile_fingerprint")
				if value == "" {
					value = textField(dep, "typecheck_fingerprint")
				}
				return !present[value]
			})
			if satisfied {
				valid[key] = meta
			}
		}
		if len(valid) == len(candidates) {
			return valid
		}
		candidates = valid
	}
}

func selectAll(entries map[string]*pyjson.Object, selections []selection) map[string]bool {
	selected := map[string]bool{}
	for _, chosen := range selections {
		for key := range selectEntries(entries, chosen) {
			selected[key] = true
		}
	}
	return selected
}

// copyEntry copies one cache entry's tree.
var copyEntry = func(source, destination string) error { return fsutil.CopyTree(source, destination, linkOrCopy) }

// hydrateCache links the entries of a shared cache that match a selection into
// the destination and returns their number.
func hydrateCache(shared, destination string, selections []selection) (int, error) {
	if shared == "" || resolved(shared) == resolved(destination) {
		return 0, nil
	}
	entries, err := loadEntries(shared)
	if err != nil || len(entries) == 0 {
		return 0, err
	}
	selected := selectAll(entries, selections)
	if len(selected) == 0 {
		return 0, nil
	}
	from, to := filepath.Join(shared, "v1/entries"), filepath.Join(destination, "v1/entries")
	if err := os.MkdirAll(to, 0o755); err != nil {
		return 0, err
	}
	copied := 0
	for key := range selected {
		entry := filepath.Join(to, key)
		if _, err := os.Stat(entry); err == nil {
			continue
		}
		added, err := stageEntry(filepath.Join(from, key), entry, to)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return copied, err
		}
		if added {
			copied++
		}
	}
	return copied, nil
}

// stageEntry publishes a complete copy of an entry; another build may publish it first.
func stageEntry(from, entry, directory string) (bool, error) {
	staging, err := os.MkdirTemp(directory, ".hydrate-")
	if err != nil {
		return false, err
	}
	defer os.RemoveAll(staging)
	staged := filepath.Join(staging, filepath.Base(entry))
	if err := copyEntry(from, staged); err != nil {
		return false, err
	}
	if err := os.Rename(staged, entry); err != nil {
		if _, present := os.Stat(entry); present != nil {
			return false, err
		}
		return false, nil
	}
	return true, nil
}

func treeSize(directory string) (int64, error) {
	files, err := fsutil.Files(directory)
	if err != nil {
		return 0, err
	}
	total := int64(0)
	for _, file := range files {
		info, err := os.Stat(file)
		if err != nil {
			return 0, err
		}
		total += info.Size()
	}
	return total, nil
}

const seedLimit = 1 << 30

func exportSeed(out io.Writer, cache, destination string, chosen selection) error {
	entries, err := loadEntries(cache)
	if err != nil {
		return err
	}
	selected := selectEntries(entries, chosen)
	if err := os.RemoveAll(destination); err != nil {
		return err
	}
	target := filepath.Join(destination, "v1/entries")
	if err := os.MkdirAll(target, 0o755); err != nil {
		return err
	}
	size := int64(0)
	for key := range selected {
		entry := filepath.Join(target, key)
		if err := copyEntry(filepath.Join(cache, "v1/entries", key), entry); err != nil {
			return err
		}
		copied, err := treeSize(entry)
		if err != nil {
			return err
		}
		size += copied
	}
	fmt.Fprintf(out, "Application seed: %d current entries, %d bytes\n", len(selected), size)
	if size >= seedLimit {
		return errors.New("current application seed exceeds the pinned runtime limit")
	}
	return nil
}

// retainCurrent removes the entries no selection uses.
func retainCurrent(out io.Writer, cache string, selections []selection) error {
	directory := filepath.Join(cache, "v1/entries")
	entries, err := loadEntries(cache)
	if err != nil {
		return err
	}
	selected := selectAll(entries, selections)
	for key := range entries {
		if !selected[key] {
			if err := os.RemoveAll(filepath.Join(directory, key)); err != nil {
				return err
			}
		}
	}
	leftovers, err := filepath.Glob(filepath.Join(directory, ".hydrate-*"))
	if err != nil {
		return err
	}
	for _, leftover := range leftovers {
		if err := os.RemoveAll(leftover); err != nil {
			return err
		}
	}
	size, err := treeSize(directory)
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "Reusable Lua cache %s: %d current entries, %d bytes\n", filepath.Base(cache), len(selected), size)
	return nil
}
