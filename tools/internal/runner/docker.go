// SPDX-License-Identifier: MIT

// Selected Docker fixture images are installed outside timed test entries, and
// the containers a shard's node leaves are removed when it ends.

package runner

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
)

const dockerSocket = "/var/run/docker.sock"

var pinnedImage = regexp.MustCompile(`^[a-z0-9][a-z0-9./:_-]*@sha256:[0-9a-f]{64}$`)

// daemon is the Docker daemon behind a socket.
type daemon struct {
	socket string
	out    io.Writer
	pull   func(args ...string) error
}

func newDaemon() daemon {
	return daemon{socket: dockerSocket, out: os.Stdout,
		pull: func(args ...string) error { return cli.Run("", args[0], args[1:]...) }}
}

func (d daemon) do(method, path string) (int, []byte, error) {
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", d.socket)
		}}}
	request, err := http.NewRequest(method, "http://docker"+path, nil)
	if err != nil {
		return 0, nil, err
	}
	response, err := client.Do(request)
	if err != nil {
		return 0, nil, err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	return response.StatusCode, body, err
}

func (d daemon) present(image string) (bool, error) {
	status, body, err := d.do(http.MethodGet, "/images/"+url.QueryEscape(image)+"/json")
	switch {
	case err != nil:
		return false, err
	case status == 200:
		return true, nil
	case status == 404:
		return false, nil
	}
	return false, fmt.Errorf("Docker fixture inspection HTTP %d: %s", status, body)
}

func (d daemon) request(method, path string) (any, error) {
	status, body, err := d.do(method, path)
	if err != nil {
		return nil, err
	}
	if status >= 300 {
		return nil, fmt.Errorf("Docker HTTP %d for %s %s: %s", status, method, path, body)
	}
	if len(body) == 0 {
		return nil, nil
	}
	return pyjson.Decode(body)
}

// teardown removes the containers whose bind mounts lie under a shard root. A
// shard's node owns the containers of its attempts. A node that ends with an
// attempt in flight (an entry that timed out, a create that completed after its
// runner ended) leaves them behind, and no later boot of that node reconciles
// them, so the shard removes them when its node has exited.
func (d daemon) teardown(root string) ([]string, error) {
	prefix := strings.TrimSuffix(root, "/") + "/"
	listed, err := d.request(http.MethodGet, "/containers/json?all=true")
	if err != nil {
		return nil, err
	}
	containers, _ := listed.([]any)
	var removed []string
	for _, item := range containers {
		container := object(item)
		if !slices.ContainsFunc(items(container, "Mounts"), func(value any) bool {
			mount := object(value)
			source := strings.TrimSuffix(text(mount, "Source", ""), "/") + "/"
			return member(mount, "Type") == "bind" && strings.HasPrefix(source, prefix)
		}) {
			continue
		}
		id := text(container, "Id", "")
		if _, err := d.request(http.MethodDelete, "/containers/"+id+"?force=true"); err != nil {
			return removed, err
		}
		removed = append(removed, id)
	}
	return removed, nil
}

func drivesDocker(document *pyjson.Object, selected map[string]bool) bool {
	for _, item := range items(document, "entries") {
		declaration := object(item)
		meta := object(member(declaration, "meta"))
		identity := text(document, "namespace", "") + ":" + text(declaration, "name", "")
		if selected[identity] && member(meta, "type") == "test" && slices.Contains(items(meta, "resources"), any("docker_daemon")) {
			return true
		}
	}
	return false
}

// dockerRequired reports whether a selected entry drives the Docker daemon.
func dockerRequired(documents []*pyjson.Object, selected map[string]bool) bool {
	return slices.ContainsFunc(documents, func(document *pyjson.Object) bool { return drivesDocker(document, selected) })
}

func fixtureImages(documents []*pyjson.Object, selected map[string]bool) ([]string, error) {
	var found []string
	for _, document := range documents {
		if !drivesDocker(document, selected) {
			continue
		}
		for _, item := range items(document, "entries") {
			declaration := object(item)
			if member(declaration, "kind") != "exec.docker" || member(object(member(declaration, "meta")), "type") != "test_support" {
				continue
			}
			image, ok := member(declaration, "image").(string)
			if !ok {
				return nil, errors.New("Docker fixture declares no image")
			}
			if !pinnedImage.MatchString(image) {
				return nil, errors.New("Docker fixture image must be digest-pinned: " + image)
			}
			found = append(found, image)
		}
	}
	slices.Sort(found)
	return slices.Compact(found), nil
}

// prepare installs the images of the selected entries and returns the seconds it took.
func (d daemon) prepare(documents []*pyjson.Object, selected map[string]bool) (float64, error) {
	started := time.Now()
	images, err := fixtureImages(documents, selected)
	if err != nil {
		return 0, err
	}
	for _, image := range images {
		cached, err := d.present(image)
		if err != nil {
			return 0, err
		}
		state := "pulling"
		if cached {
			state = "cached"
		}
		fmt.Fprintf(d.out, "Docker fixture %s: %s\n", image, state)
		if !cached {
			if err := d.pull("docker", "--host", "unix://"+filepath.Clean(d.socket), "pull", image); err != nil {
				return 0, err
			}
		}
	}
	elapsed := time.Since(started).Seconds()
	if len(images) > 0 {
		fmt.Fprintf(d.out, "Docker fixture preparation: %.3fs\n", elapsed)
	}
	return elapsed, nil
}
