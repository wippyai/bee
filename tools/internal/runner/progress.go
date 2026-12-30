// SPDX-License-Identifier: MIT

package runner

import (
	"cmp"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/wippyai/bee/tools/internal/pytext"
)

var (
	ansi       = regexp.MustCompile("\x1b\\[[0-?]*[ -/]*[@-~]")
	progress   = regexp.MustCompile(`^\s+\S+\s+(\S+)\s+\((\d+)/(\d+)\)\s+(\S+)`)
	caseLine   = regexp.MustCompile(`^\s+[ox] (.+?)\s+(<1ms|[\d.]+(?:ms|s))$`)
	summary    = regexp.MustCompile(`(?m)^\s+(\d+) (?:passed|tests)(?:\s+(\d+) failed)?(?:\s+(\d+) skipped)?\s+(<1ms|[\d.]+(?:ms|s))$`)
	whole      = regexp.MustCompile(`\A(?:\s+(\d+) (?:passed|tests)(?:\s+(\d+) failed)?(?:\s+(\d+) skipped)?\s+(<1ms|[\d.]+(?:ms|s)))\z`)
	groupLine  = regexp.MustCompile(`^\s+[ox] \S+ \(\d+\)`)
	suiteCount = regexp.MustCompile(` \(\d+\) (?:\d+/\d+|\d+ failed)`)
	filterLine = regexp.MustCompile(`(?m)^  Filter: (.+)$`)
	failedCase = regexp.MustCompile(`^\s+x (.+)$`)
	groupTotal = regexp.MustCompile(`^\s+x \S+ \(\d+\)`)
)

func seconds(value string) float64 {
	if value == "<1ms" {
		return .0005
	}
	scale := 1.0
	if number, ok := strings.CutSuffix(value, "ms"); ok {
		value, scale = number, 1000
	}
	number, _ := strconv.ParseFloat(strings.TrimSuffix(value, "s"), 64)
	return number / scale
}

type testKey struct{ suite, number, name string }

type shortName struct{ suite, name string }

// tracker follows the runner's progress lines to the entry that is running.
type tracker struct {
	candidates map[shortName][]string
	positions  map[shortName]int
	current    string
	previous   testKey
}

func newTracker(selected *entrySet) *tracker {
	t := &tracker{candidates: map[shortName][]string{}, positions: map[shortName]int{}}
	ordered := slices.Clone(selected.names)
	slices.SortFunc(ordered, func(a, b string) int {
		x, y := selected.by[a], selected.by[b]
		return cmp.Or(strings.Compare(x.suite, y.suite), cmp.Compare(x.order, y.order), strings.Compare(a, b))
	})
	for _, identity := range ordered {
		_, name, _ := strings.Cut(identity, ":")
		name, _, _ = strings.Cut(name, ":")
		key := shortName{selected.by[identity].suite, name}
		t.candidates[key] = append(t.candidates[key], identity)
	}
	return t
}

func progressKey(line string) (testKey, bool) {
	found := progress.FindStringSubmatch(line)
	if found == nil {
		return testKey{}, false
	}
	return testKey{found[1], found[2], found[4]}, true
}

func (t *tracker) advance(line string) {
	key, ok := progressKey(line)
	if !ok || key == t.previous {
		return
	}
	short := shortName{key.suite, key.name}
	names, position := t.candidates[short], t.positions[short]
	t.current = ""
	if position < len(names) {
		t.current = names[position]
	}
	t.positions[short] = position + 1
	t.previous = key
}

// timeline measures entries from their first progress event through runner completion.
type timeline struct {
	progress  *tracker
	started   *float64
	durations map[string]float64
}

func newTimeline(selected *entrySet) *timeline {
	return &timeline{progress: newTracker(selected), durations: map[string]float64{}}
}

func (t *timeline) finish(now float64) {
	if t.started != nil && t.progress.current != "" {
		t.durations[t.progress.current] = now - *t.started
	}
	t.started = nil
}

func (t *timeline) line(line string, now float64) {
	line = ansi.ReplaceAllString(line, "")
	if key, ok := progressKey(line); ok {
		if key != t.progress.previous {
			t.finish(now)
			t.progress.advance(line)
			t.started = &now
		}
	} else if groupLine.MatchString(line) || whole.MatchString(line) {
		t.finish(now)
	}
}

// cleaned strips terminal control from output and narrows the selection to the
// filter the log reports.
func cleaned(output string, selected *entrySet) (string, *entrySet) {
	clean := strings.ReplaceAll(ansi.ReplaceAllString(output, ""), "\r", "\n")
	if filters := filterLine.FindStringSubmatch(clean); filters != nil {
		selected = selected.matching(strings.Split(filters[1], ", "))
	}
	return clean, selected
}

type caseTime struct {
	suite, test string
	seconds     float64
}

// measure associates the runner's per-entry progress with each case duration.
func measure(output string, selected *entrySet) (string, map[string]float64, []caseTime) {
	clean, selected := cleaned(output, selected)
	tracked := newTracker(selected)
	measured := map[string]float64{}
	var cases []caseTime
	for _, line := range pytext.Lines(clean, false) {
		if progress.MatchString(line) {
			tracked.advance(line)
			continue
		}
		found := caseLine.FindStringSubmatch(line)
		if found != nil && tracked.current != "" && !suiteCount.MatchString(found[1]) {
			elapsed := seconds(found[2])
			measured[tracked.current] += elapsed
			cases = append(cases, caseTime{tracked.current, found[1], elapsed})
		}
	}
	return clean, measured, cases
}

// failures names the entries a runner log reports a failed case or a failed
// entry for.
func failures(output string, selected *entrySet) []string {
	clean, selected := cleaned(output, selected)
	tracked := newTracker(selected)
	failed := map[string]bool{}
	for _, line := range pytext.Lines(clean, false) {
		if progress.MatchString(line) {
			tracked.advance(line)
			line = line[strings.LastIndexByte(line, '%')+1:]
		}
		if failedCase.MatchString(line) && !groupTotal.MatchString(line) && tracked.current != "" {
			failed[tracked.current] = true
		}
	}
	names := []string{}
	for name := range failed {
		names = append(names, name)
	}
	slices.Sort(names)
	return names
}

func entryDurations(clock, cases, completed map[string]float64) map[string]float64 {
	values := map[string]float64{}
	for _, source := range []map[string]float64{clock, cases} {
		for name, value := range source {
			values[name] = max(values[name], value)
		}
	}
	for name, value := range completed {
		values[name] = value
	}
	return values
}
