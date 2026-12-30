package runner

import (
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

var image = "node@sha256:" + strings.Repeat("a", 64)

func fixtureDocument(t *testing.T, pinned string) []*pyjson.Object {
	t.Helper()
	return []*pyjson.Object{decoded(t, `{"namespace": "fixture", "entries": [
		{"name": "readiness", "meta": {"type": "test", "resources": ["docker_daemon"]}},
		{"name": "plain", "meta": {"type": "test"}},
		{"name": "executor", "kind": "exec.docker", "meta": {"type": "test_support"}, "image": "`+pinned+`"},
		{"name": "refused_executor", "kind": "exec.docker", "meta": {"type": "test_support"}, "image": "`+pinned+`"},
		{"name": "product_executor", "kind": "exec.docker", "image": "product:latest"}]}`)}
}

type call struct{ method, path string }

// serve stands a daemon on a socket, answering each request with reply.
func serve(t *testing.T, reply func(call) (int, string)) (daemon, *[]call, *[][]string) {
	t.Helper()
	directory, err := os.MkdirTemp(".", "sock")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(directory) })
	socket := filepath.Join(directory, "d")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	calls, pulls := &[]call{}, &[][]string{}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		made := call{r.Method, r.URL.RequestURI()}
		*calls = append(*calls, made)
		status, body := reply(made)
		w.WriteHeader(status)
		io.WriteString(w, body)
	})}
	go server.Serve(listener)
	t.Cleanup(func() { server.Close() })
	return daemon{socket: socket, out: io.Discard, pull: func(args ...string) error {
		*pulls = append(*pulls, args)
		return nil
	}}, calls, pulls
}

func only(name string) map[string]bool { return map[string]bool{"fixture:" + name: true} }

func TestReadinessAloneInstallsThePinnedFixtureOnceAndWarmRunsUseIt(t *testing.T) {
	present := false
	d, calls, pulls := serve(t, func(call) (int, string) {
		if present {
			return 200, "{}"
		}
		present = true
		return 404, "{}"
	})
	for range 2 {
		if _, err := d.prepare(fixtureDocument(t, image), only("readiness")); err != nil {
			t.Fatal(err)
		}
	}
	inspect := call{"GET", "/images/node%40sha256%3A" + strings.Repeat("a", 64) + "/json"}
	if !slices.Equal(*calls, []call{inspect, inspect}) {
		t.Fatal(*calls)
	}
	want := []string{"docker", "--host", "unix://" + d.socket, "pull", image}
	if len(*pulls) != 1 || !slices.Equal((*pulls)[0], want) {
		t.Fatal(*pulls)
	}
}

func TestOtherShardsDoNotContactDocker(t *testing.T) {
	d, calls, pulls := serve(t, func(call) (int, string) { return 500, "" })
	if _, err := d.prepare(fixtureDocument(t, image), only("plain")); err != nil || len(*calls)+len(*pulls) != 0 {
		t.Fatal(err, *calls, *pulls)
	}
}

func TestFloatingFixtureTagsFailBeforeContactingDocker(t *testing.T) {
	d, calls, _ := serve(t, func(call) (int, string) { return 200, "{}" })
	_, err := d.prepare(fixtureDocument(t, "node:latest"), only("readiness"))
	if err == nil || !strings.Contains(err.Error(), "digest-pinned") || len(*calls) != 0 {
		t.Fatal(err, *calls)
	}
}

func TestAPullFailureStopsSetupWithoutAnotherAttempt(t *testing.T) {
	d, _, _ := serve(t, func(call) (int, string) { return 404, "{}" })
	attempts := 0
	failure := errors.New("pull failed")
	d.pull = func(...string) error { attempts++; return failure }
	if _, err := d.prepare(fixtureDocument(t, image), only("readiness")); !errors.Is(err, failure) || attempts != 1 {
		t.Fatal(err, attempts)
	}
}

func TestInspectionDistinguishesAbsenceFromADaemonFailure(t *testing.T) {
	for status, want := range map[int]bool{200: true, 404: false, 500: false} {
		d, _, _ := serve(t, func(call) (int, string) { return status, `{"message":"fixture daemon failure"}` })
		present, err := d.present(image)
		if status == 500 {
			if err == nil || !strings.Contains(err.Error(), "500") || !strings.Contains(err.Error(), "fixture daemon failure") {
				t.Error(err)
			}
		} else if err != nil || present != want {
			t.Error(status, present, err)
		}
	}
}

func TestTeardownRemovesOnlyTheContainersThatMountTheShard(t *testing.T) {
	shard := "/work/tests/.wippy/runs/run/shard-01"
	id := func(letter string) string { return strings.Repeat(letter, 64) }
	listed := `[
		{"Id": "` + id("a") + `", "Mounts": [{"Type": "bind", "Source": "` + shard + `/.wippy/placement-project"}]},
		{"Id": "` + id("b") + `", "Mounts": [{"Type": "bind", "Source": "` + shard + `-other/.wippy/placement-project"}]},
		{"Id": "` + id("c") + `", "Mounts": [{"Type": "volume", "Source": "/var/lib/docker/volumes/pg/_data"}]},
		{"Id": "` + id("d") + `", "Mounts": []}]`
	d, calls, _ := serve(t, func(made call) (int, string) {
		if made.method == "GET" {
			return 200, listed
		}
		return 204, ""
	})
	removed, err := d.teardown(shard)
	if err != nil || !slices.Equal(removed, []string{id("a")}) {
		t.Fatal(removed, err)
	}
	want := []call{{"GET", "/containers/json?all=true"}, {"DELETE", "/containers/" + id("a") + "?force=true"}}
	if !slices.Equal(*calls, want) {
		t.Fatal(*calls)
	}
}

func TestTeardownReportsARefusedRemoval(t *testing.T) {
	d, _, _ := serve(t, func(made call) (int, string) {
		if made.method == "GET" {
			return 200, `[{"Id": "` + strings.Repeat("a", 64) + `", "Mounts": [{"Type": "bind", "Source": "/work/shard-01/x"}]}]`
		}
		return 409, "removal refused"
	})
	if _, err := d.teardown("/work/shard-01"); err == nil || !strings.Contains(err.Error(), "409") || !strings.Contains(err.Error(), "removal refused") {
		t.Fatal(err)
	}
}

func TestRequestsReportDaemonFailuresWithTheirBody(t *testing.T) {
	status, body := 409, `{"message":"container is in use"}`
	d, _, _ := serve(t, func(call) (int, string) { return status, body })
	_, err := d.request("DELETE", "/containers/x?force=true")
	if err == nil || !strings.Contains(err.Error(), "409") || !strings.Contains(err.Error(), "container is in use") {
		t.Fatal(err)
	}
	status, body = 204, ""
	if value, err := d.request("DELETE", "/containers/x?force=true"); err != nil || value != nil {
		t.Fatal(value, err)
	}
}
