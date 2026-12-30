package runner

import (
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

func repeat(value float64, count int) []float64 {
	out := make([]float64, count)
	for i := range out {
		out[i] = value
	}
	return out
}

func budget(t *testing.T, l limits, identity string, samples []float64) float64 {
	t.Helper()
	measured := costs{}
	if samples != nil {
		measured[identity] = samples
	}
	seconds, err := l.deadline(identity, measured)
	if err != nil {
		t.Fatal(err)
	}
	return seconds
}

func percentile(t *testing.T, l limits, samples []float64) float64 {
	t.Helper()
	value, known, err := l.cost(samples)
	if err != nil || !known {
		t.Fatal(value, known, err)
	}
	return value
}

func expect(t *testing.T, got, want float64) {
	t.Helper()
	if got != want {
		t.Errorf("got %v, want %v", got, want)
	}
}

func TestCostsTightenDeadlinesWithoutRaisingTheDefaultOrExplicitCeiling(t *testing.T) {
	expect(t, budget(t, limits{}, "fast", repeat(.2, 5)), 6)
	expect(t, budget(t, limits{}, "slow", repeat(40, 5)), 30)
	expect(t, budget(t, limits{timeout: "10s"}, "slow", repeat(40, 5)), 10)
	expect(t, budget(t, limits{}, "unmeasured", nil), 30)
}

func TestASingleSampleIsNoBudget(t *testing.T) {
	expect(t, budget(t, limits{timeout: "60s"}, "once", []float64{1.876}), 60)
	expect(t, budget(t, limits{timeout: "60s"}, "few", repeat(1, 4)), 60)
}

func TestInternalEntriesReadThe95thPercentile(t *testing.T) {
	expect(t, percentile(t, limits{}, append(repeat(1, 19), 20)), 1)
	expect(t, percentile(t, limits{}, []float64{1, 1, 1, 1, 3}), 3)
}

func TestExternalEntriesNeedTheirOwnTailAndMoreSamples(t *testing.T) {
	external := limits{latency: "external", timeout: "60s"}
	expect(t, budget(t, external, "docker", repeat(1.9, 9)), 60)
	samples := append(repeat(1.9, 19), 11.5)
	expect(t, percentile(t, external, samples), 11.5)
	expect(t, budget(t, external, "docker", samples), 28)
	expect(t, budget(t, limits{timeout: "60s"}, "docker", samples), 9)
}

func TestUnknownLatencyClassIsRefused(t *testing.T) {
	if _, err := (limits{latency: "slow"}).deadline("x", costs{"x": repeat(1, 10)}); err == nil {
		t.Fatal("accepted")
	}
}

func decoded(t *testing.T, content string) *pyjson.Object {
	t.Helper()
	value, err := pyjson.Decode([]byte(content))
	if err != nil {
		t.Fatal(err)
	}
	return object(value)
}

func TestSuiteBudgetUsesOnlySelectedEntriesAndPreservesSeparateSuites(t *testing.T) {
	document := decoded(t, `{"namespace": "fixture", "entries": [
		{"name": "a", "meta": {"type": "test", "suite": "bee"}}, {"name": "b", "meta": {"type": "test", "suite": "bee"}},
		{"name": "c", "meta": {"type": "test", "suite": "docker"}}, {"name": "helper", "meta": {"type": "test_support", "suite": "bee"}}]}`)
	limits, err := suiteLimits([]*pyjson.Object{document}, map[string]bool{"fixture:a": true, "fixture:c": true},
		costs{"fixture:a": repeat(10, 5), "fixture:b": repeat(1000, 5), "fixture:c": repeat(2, 5)})
	if err != nil || len(limits) != 2 || limits["bee"] != 50 || limits["docker"] != 34 {
		t.Fatal(limits, err)
	}
}

func TestRecordAppendsPassingEntriesAndKeepsTheNewestSamples(t *testing.T) {
	recorded := pyjson.O("fixture:a", func() []any {
		out := make([]any, retained)
		for i := range out {
			out[i] = 0.5
		}
		return out
	}())
	report := decoded(t, `{"results": [{"code": 0, "failed": [], "durations": {"fixture:a": 1.0}},
		{"code": 1, "failed": ["fixture:b"], "durations": {"fixture:b": 9.0, "fixture:c": 2.0}}]}`)
	updated, err := record(recorded, []*pyjson.Object{report})
	if err != nil {
		t.Fatal(err)
	}
	a := items(updated, "fixture:a")
	if _, present := updated.Get("fixture:b"); present || len(a) != retained || a[retained-1] != 1.0 ||
		!pyjson.Equal(member(updated, "fixture:c"), []any{2.0}) {
		t.Fatal(pyjson.Dump(updated, pyjson.Format{}))
	}
}
