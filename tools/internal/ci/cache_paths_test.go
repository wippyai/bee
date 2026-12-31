package ci

import (
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The key step compiles the tooling before the platform cache is restored, so it
// writes to Go caches of its own: the restore unpacks into the shared ones.
func TestTheKeyStepBuildsOutsideTheRestoredGoCaches(t *testing.T) {
	for _, step := range field(document(t, ".github/actions/setup-bee/action.yml"), "runs", "steps").([]any) {
		if textField(step, "id") != "key" {
			continue
		}
		for _, name := range []string{"GOMODCACHE", "GOCACHE"} {
			if path := textField(step, "env", name); !strings.HasPrefix(path, "${{ runner.temp }}/") {
				t.Error("the key step shares", name, path)
			}
		}
		return
	}
	t.Fatal("no key step")
}

// The test jobs compile the suite runner, so the warmed platform cache holds it.
func TestWarmingCompilesTheSuiteRunnerWhereSuitesRun(t *testing.T) {
	root := t.TempDir()
	write(t, root, "wippy.build.json", `{"runtime": {"module": "runtime", "tags": ["fts5"]}, "native": []}`)
	write(t, root, ".wippy/bin/wippy.go.mod", "module fixture\n")
	write(t, root, ".wippy/bin/wippy.go.sum", "")
	for release, wanted := range map[string]bool{"linux/amd64": true, "linux/arm64": true, "darwin/arm64": false} {
		c := quiet(root)
		built := false
		c.execute = func(dir string, env []string, name string, args ...string) error {
			if slices.Contains(args, "./cmd/beetest") {
				built = true
				if dir != filepath.Join(root, "tools") || setting(env, "CGO_ENABLED") != "1" || setting(env, "GOWORK") != "off" ||
					slices.Contains(args, "-trimpath") {
					t.Error("the runner is compiled unlike the Makefile compiles it", dir, args)
				}
			}
			return nil
		}
		if err := c.warm(release); err != nil {
			t.Fatal(err)
		}
		if built != wanted {
			t.Error(release, "compiles the suite runner:", built)
		}
	}
	if !slices.Contains(toolchainSources, "tools/go.sum") {
		t.Error("the platform cache key misses the modules of the suite runner")
	}
}

// A job that restores the Go caches through setup-bee compiles nothing into them
// beforehand: an earlier make step writes to Go caches of its own.
func TestStepsBeforeTheCacheRestoreBuildOutsideTheRestoredGoCaches(t *testing.T) {
	for _, workflow := range []string{".github/workflows/ci.yml", ".github/workflows/release.yml"} {
		jobs := field(document(t, workflow), "jobs").(object)
		for _, name := range jobs.Keys() {
			job, _ := jobs.Get(name)
			steps, _ := field(job, "steps").([]any)
			var early []any
			restores := false
			for _, step := range steps {
				if strings.HasSuffix(textField(step, "uses"), "/setup-bee") {
					restores = true
					break
				}
				early = append(early, step)
			}
			if !restores {
				continue
			}
			for _, step := range early {
				if !strings.Contains(textField(step, "run"), "make ") {
					continue
				}
				for _, cache := range []string{"GOMODCACHE", "GOCACHE"} {
					if path := textField(step, "env", cache); !strings.HasPrefix(path, "${{ runner.temp }}/") {
						t.Error(workflow, name, "runs make before the cache restore sharing", cache, path)
					}
				}
			}
		}
	}
}
