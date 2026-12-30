// SPDX-License-Identifier: MIT

// Package runner runs native Wippy suite selections in independent,
// duration-balanced workspaces, and boots the application in isolation.
package runner

import (
	"cmp"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// entry is one declared test entry.
type entry struct {
	suite  string
	source string
	order  float64
}

// entrySet keeps entries in the order they were added, which the plan follows.
type entrySet struct {
	names []string
	by    map[string]entry
}

func newEntrySet() *entrySet { return &entrySet{by: map[string]entry{}} }

func (s *entrySet) add(name string, value entry) {
	if _, present := s.by[name]; !present {
		s.names = append(s.names, name)
	}
	s.by[name] = value
}

func (s *entrySet) subset(names []string) *entrySet {
	out := newEntrySet()
	for _, name := range names {
		out.add(name, s.by[name])
	}
	return out
}

// matching keeps the entries whose name holds one of the patterns.
func (s *entrySet) matching(patterns []string) *entrySet {
	out := newEntrySet()
	for _, name := range s.names {
		if slices.ContainsFunc(patterns, func(pattern string) bool { return strings.Contains(name, pattern) }) {
			out.add(name, s.by[name])
		}
	}
	return out
}

func pathOrder(a, b string) int { return slices.Compare(strings.Split(a, "/"), strings.Split(b, "/")) }

// indexFiles lists the _index.yaml files below a directory in path order.
func indexFiles(directory string) ([]string, error) {
	files, err := fsutil.Files(directory)
	if err != nil {
		return nil, err
	}
	files = slices.DeleteFunc(files, func(path string) bool { return filepath.Base(path) != "_index.yaml" })
	slices.SortFunc(files, pathOrder)
	return files, nil
}

func object(value any) *pyjson.Object {
	found, _ := value.(*pyjson.Object)
	return found
}

func member(parent *pyjson.Object, key string) any {
	value, _ := parent.Get(key)
	return value
}

func text(parent *pyjson.Object, key, fallback string) string {
	if value, present := parent.Get(key); present {
		return fmt.Sprint(value)
	}
	return fallback
}

func items(parent *pyjson.Object, key string) []any {
	list, _ := member(parent, key).([]any)
	return list
}

func number(value any) (float64, error) {
	return strconv.ParseFloat(fmt.Sprint(value), 64)
}

func loadDocument(path string) (*pyjson.Object, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	value, err := yamlload.Load(data)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	document := object(value)
	if document == nil {
		return nil, errors.New(path + " is not a mapping")
	}
	return document, nil
}

// discover reads the test entries below tests/lua.
func discover(tests string) (*entrySet, error) {
	found := newEntrySet()
	indexes, err := indexFiles(filepath.Join(tests, "lua"))
	if err != nil {
		return nil, err
	}
	for _, index := range indexes {
		document, err := loadDocument(index)
		if err != nil {
			return nil, err
		}
		for _, item := range items(document, "entries") {
			declared := object(item)
			meta := object(member(declared, "meta"))
			if member(meta, "type") != "test" {
				continue
			}
			order := 0.0
			if value, present := meta.Get("order"); present {
				if order, err = number(value); err != nil {
					return nil, fmt.Errorf("%s: order: %w", index, err)
				}
			}
			source := text(declared, "source", "")
			found.add(text(document, "namespace", "")+":"+text(declared, "name", ""), entry{
				suite:  text(meta, "suite", "other"),
				source: filepath.Join(filepath.Dir(index), strings.TrimPrefix(source, "file://")),
				order:  order,
			})
		}
	}
	return found, nil
}

// sum adds the values with compensation for the rounding of each step.
func sum(values []float64) float64 {
	total, correction := 0.0, 0.0
	for _, value := range values {
		next := total + value
		if math.Abs(total) >= math.Abs(value) {
			correction += (total - next) + value
		} else {
			correction += (value - next) + total
		}
		total = next
	}
	return total + correction
}

func weight(durations map[string]float64, names []string) float64 {
	values := make([]float64, len(names))
	for i, name := range names {
		if value, known := durations[name]; known {
			values[i] = value
		} else {
			values[i] = 1
		}
	}
	return sum(values)
}

// balance splits the selection into at most count shards of similar measured
// duration. Docker entries share one shard, and entries whose names contain one
// another stay together, since a native filter selects by substring.
func balance(selected *entrySet, durations map[string]float64, count int) [][]string {
	var docker, others []string
	for _, name := range selected.names {
		if selected.by[name].suite == "bee_docker" {
			docker = append(docker, name)
		} else {
			others = append(others, name)
		}
	}
	if len(docker) > 0 && count > 1 {
		slices.Sort(docker)
		groups := [][]string{docker}
		if len(others) > 0 {
			groups = append(groups, balance(selected.subset(others), durations, count-1)...)
		}
		return groups
	}
	groups := make([][]string, min(count, len(selected.names)))
	weights := make([]float64, len(groups))
	parents := map[string]string{}
	for _, name := range selected.names {
		parents[name] = name
	}
	parent := func(name string) string {
		for parents[name] != name {
			name = parents[name]
		}
		return name
	}
	for _, name := range selected.names {
		for _, other := range selected.names {
			if name != other && strings.Contains(other, name) {
				parents[parent(other)] = parent(name)
			}
		}
	}
	var roots []string
	bundles := map[string][]string{}
	for _, name := range selected.names {
		root := parent(name)
		if bundles[root] == nil {
			roots = append(roots, root)
		}
		bundles[root] = append(bundles[root], name)
	}
	ordered := make([][]string, len(roots))
	for i, root := range roots {
		ordered[i] = bundles[root]
	}
	slices.SortStableFunc(ordered, func(a, b []string) int {
		return cmp.Or(cmp.Compare(weight(durations, b), weight(durations, a)), strings.Compare(slices.Min(a), slices.Min(b)))
	})
	for _, bundle := range ordered {
		target := 0
		for index := range groups {
			if weights[index] < weights[target] {
				target = index
			}
		}
		groups[target] = append(groups[target], slices.Sorted(slices.Values(bundle))...)
		weights[target] += weight(durations, bundle)
	}
	return slices.DeleteFunc(groups, func(group []string) bool { return len(group) == 0 })
}

// shard is one group of the plan under its number in the whole plan.
type shard struct {
	number int
	names  []string
}

// selectShards keeps global shard numbers when running one CI matrix selection.
func selectShards(groups [][]string, only *int) ([]shard, error) {
	if only != nil && (*only < 1 || *only > len(groups)) {
		return nil, fmt.Errorf("--shard must be between 1 and %d", len(groups))
	}
	var selected []shard
	for index, group := range groups {
		if only == nil || index+1 == *only {
			selected = append(selected, shard{index + 1, group})
		}
	}
	return selected, nil
}
