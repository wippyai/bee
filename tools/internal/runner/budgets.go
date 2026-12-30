// SPDX-License-Identifier: MIT

// Entry and suite deadlines derive from measured execution cost distributions.
// Each entry keeps its recent passing costs. Its deadline is twice a high
// percentile of them plus a constant margin, never above the entry's declared
// ceiling. An entry whose meta declares `latency: external` drives an external
// runtime (Docker, a real CLI); its cost follows that runtime's latency tail, so
// its budget needs more samples and reads the top of its own distribution. An
// entry with too few samples keeps its declared ceiling.

package runner

import (
	"errors"
	"fmt"
	"io/fs"
	"math"
	"os"
	"slices"
	"strconv"
	"strings"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

type latencyClass struct {
	percentile float64
	samples    int
}

var latencyClasses = map[string]latencyClass{"internal": {.95, 5}, "external": {1, 10}}

const retained = 20

// costs holds the recent passing durations of each entry.
type costs map[string][]float64

// limits is what an entry declares about its deadline.
type limits struct{ timeout, latency string }

func declared(meta *pyjson.Object) limits {
	return limits{text(meta, "timeout", ""), text(meta, "latency", "internal")}
}

func (l limits) ceiling() (float64, error) {
	value := l.timeout
	if value == "" {
		value = "30s"
	}
	return strconv.ParseFloat(strings.TrimSuffix(value, "s"), 64)
}

// cost is the class percentile of samples by nearest rank; observed is false
// below the class sample count.
func (l limits) cost(samples []float64) (value float64, observed bool, err error) {
	name := l.latency
	if name == "" {
		name = "internal"
	}
	class, known := latencyClasses[name]
	if !known {
		return 0, false, fmt.Errorf("unknown latency class '%s'", name)
	}
	if len(samples) < class.samples {
		return 0, false, nil
	}
	ordered := slices.Sorted(slices.Values(samples))
	return ordered[max(0, int(math.Ceil(class.percentile*float64(len(ordered))))-1)], true, nil
}

// deadline is the seconds an entry may take.
func (l limits) deadline(identity string, measured costs) (float64, error) {
	limit, err := l.ceiling()
	if err != nil {
		return 0, err
	}
	observed, known, err := l.cost(measured[identity])
	if err != nil || !known {
		return limit, err
	}
	return min(limit, max(5, math.Ceil(observed*2+5))), nil
}

// suiteLimits gives each suite of the selected entries one shared budget.
func suiteLimits(documents []*pyjson.Object, selected map[string]bool, measured costs) (map[string]int, error) {
	totals := map[string]float64{}
	for _, document := range documents {
		for _, item := range items(document, "entries") {
			declaration := object(item)
			meta := object(member(declaration, "meta"))
			identity := text(document, "namespace", "") + ":" + text(declaration, "name", "")
			if member(meta, "type") != "test" || !selected[identity] {
				continue
			}
			l := declared(meta)
			observed, known, err := l.cost(measured[identity])
			if err != nil {
				return nil, err
			}
			if !known {
				if observed, err = l.ceiling(); err != nil {
					return nil, err
				}
			}
			totals[text(meta, "suite", "other")] += observed
		}
	}
	out := map[string]int{}
	for suite, total := range totals {
		out[suite] = max(30, int(math.Ceil(total*2+30)))
	}
	return out, nil
}

func readJSON(path string) (*pyjson.Object, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	value, err := pyjson.Decode(data)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	found := object(value)
	if found == nil {
		return nil, errors.New(path + " is not a JSON object")
	}
	return found, nil
}

func readOptional(path string) (*pyjson.Object, error) {
	found, err := readJSON(path)
	if errors.Is(err, fs.ErrNotExist) {
		return pyjson.O(), nil
	}
	return found, err
}

func writeIndented(path string, value any) error {
	return os.WriteFile(path, []byte(pyjson.Dump(value, pyjson.Format{Indent: 2})+"\n"), 0o644)
}

func samples(recorded *pyjson.Object) (costs, error) {
	out := costs{}
	for _, identity := range recorded.Keys() {
		for _, value := range items(recorded, identity) {
			sample, err := number(value)
			if err != nil {
				return nil, fmt.Errorf("invalid cost for %s", identity)
			}
			out[identity] = append(out[identity], sample)
		}
	}
	return out, nil
}

// record appends each passing entry's cost and keeps the newest samples. An
// entry the shard reports failed (an assertion, a timeout) contributes nothing:
// its cost is censored by the failure, not measured.
func record(recorded *pyjson.Object, reports []*pyjson.Object) (*pyjson.Object, error) {
	merged := map[string][]any{}
	for _, identity := range recorded.Keys() {
		merged[identity] = slices.Clone(items(recorded, identity))
	}
	for _, report := range reports {
		for _, item := range items(report, "results") {
			result := object(item)
			failed := items(result, "failed")
			durations := object(member(result, "durations"))
			for _, identity := range durations.Keys() {
				if slices.Contains(failed, any(identity)) {
					continue
				}
				elapsed, err := number(member(durations, identity))
				if err != nil || math.IsNaN(elapsed) || math.IsInf(elapsed, 0) || elapsed < 0 {
					return nil, fmt.Errorf("invalid cost for %s", identity)
				}
				rounded, _ := strconv.ParseFloat(strconv.FormatFloat(elapsed, 'f', 3, 64), 64)
				merged[identity] = append(merged[identity], rounded)
			}
		}
	}
	names := make([]string, 0, len(merged))
	for identity := range merged {
		names = append(names, identity)
	}
	slices.Sort(names)
	out := pyjson.O()
	for _, identity := range names {
		list := merged[identity]
		out.Set(identity, list[max(0, len(list)-retained):])
	}
	return out, nil
}

// recordBudgets appends the reports' passing costs to the budget samples.
func recordBudgets(path string, reports []*pyjson.Object) error {
	recorded, err := readOptional(path)
	if err != nil {
		return err
	}
	updated, err := record(recorded, reports)
	if err != nil {
		return err
	}
	return writeIndented(path, updated)
}
