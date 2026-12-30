package release

import (
	"crypto/sha256"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

type fixture struct {
	replies [][]byte
	urls    []string
	runs    [][]string
}

func (f *fixture) publisher(root string) publisher {
	return publisher{root: root,
		download: func(url string) ([]byte, error) {
			f.urls = append(f.urls, url)
			reply := f.replies[0]
			f.replies = f.replies[1:]
			return reply, nil
		},
		run: func(dir, name string, args ...string) error {
			f.runs = append(f.runs, append([]string{name}, args...))
			return nil
		}}
}

func TestPublishesTheVerifiedReleasePackWithoutRepacking(t *testing.T) {
	version := "0.2.0-alpha.1"
	pack := []byte("exact embedded pack")
	checksum := fmt.Appendf(nil, "%x  bee-%s.wapp\n", sha256.Sum256(pack), version)
	directory, root := t.TempDir(), t.TempDir()
	f := &fixture{replies: [][]byte{pack, checksum}}
	if err := f.publisher(root).publish(version, "fixture-wippy", directory); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(directory, "bee-"+version+".wapp")
	want := []string{"fixture-wippy", "publish", "--config", root, "--wapp", target, "--version", version}
	if len(f.runs) != 1 || !slices.Equal(f.runs[0], want) {
		t.Fatalf("%q", f.runs)
	}
	if got, _ := os.ReadFile(target); string(got) != string(pack) {
		t.Fatalf("%q", got)
	}
	if f.urls[0] != "https://github.com/wippyai/bee/releases/download/v"+version+"/bee-"+version+".wapp" {
		t.Fatal(f.urls[0])
	}
}

func TestNeverPublishesABadChecksumOrAnotherFilename(t *testing.T) {
	digest := fmt.Sprintf("%x", sha256.Sum256([]byte("pack")))
	for _, checksum := range []string{fmt.Sprintf("%064d  bee-0.2.0-alpha.1.wapp\n", 0), digest + "  different.wapp\n", "bad checksum"} {
		f := &fixture{replies: [][]byte{[]byte("pack"), []byte(checksum)}}
		if err := f.publisher(t.TempDir()).publish("0.2.0-alpha.1", "fixture-wippy", t.TempDir()); err == nil || len(f.runs) != 0 {
			t.Errorf("%q: %v %q", checksum, err, f.runs)
		}
	}
}

func TestRejectsAVersionThatCanEscapeTheReleaseDirectory(t *testing.T) {
	f := &fixture{}
	if err := f.publisher(t.TempDir()).publish("../../bad", "fixture-wippy", t.TempDir()); err == nil || len(f.urls) != 0 {
		t.Fatal(err, f.urls)
	}
}

func TestDownloadRefusesAFailedResponse(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/found" {
			http.NotFound(w, r)
			return
		}
		w.Write([]byte("body"))
	}))
	defer server.Close()
	if data, err := download(server.URL + "/found"); err != nil || string(data) != "body" {
		t.Fatal(string(data), err)
	}
	if _, err := download(server.URL + "/absent"); err == nil {
		t.Fatal("a missing asset downloads")
	}
}
