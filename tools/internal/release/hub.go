// SPDX-License-Identifier: MIT

package release

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pytext"
	"github.com/wippyai/bee/tools/internal/semver"
)

const releases = "https://github.com/wippyai/bee/releases/download/"

// stall is how long a download waits without receiving anything.
const stall = 60 * time.Second

var checksumDigest = regexp.MustCompile(`^[0-9a-f]{64}$`)

type publisher struct {
	root     string
	download func(url string) ([]byte, error)
	run      func(dir, name string, args ...string) error
}

// HubPublish verifies and publishes the exact Bee pack attached to a GitHub release.
func HubPublish(args []string) error {
	flags := flag.NewFlagSet("hub-publish", flag.ContinueOnError)
	version := flags.String("version", "", "release version without the v prefix")
	wippy := flags.String("wippy", "", "wippy executable")
	if err := flags.Parse(args); err != nil {
		return &cli.Exit{Code: 2}
	}
	given := map[string]bool{}
	flags.Visit(func(f *flag.Flag) { given[f.Name] = true })
	if !given["version"] || !given["wippy"] || flags.NArg() > 0 {
		return cli.Usage("usage: hub-publish --version VERSION --wippy WIPPY")
	}
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	p := publisher{root: root, download: download, run: cli.Run}
	return p.publish(*version, *wippy, filepath.Join(root, ".wippy/hub-publish", *version))
}

func (p publisher) publish(version, wippy, directory string) error {
	if !semver.Valid(version) {
		return errors.New("VERSION must be a semantic version without the v prefix")
	}
	name := "bee-" + version + ".wapp"
	base := releases + "v" + version
	pack, err := p.download(base + "/" + name)
	if err != nil {
		return err
	}
	proof, err := p.download(base + "/" + name + ".sha256")
	if err != nil {
		return err
	}
	for _, b := range proof {
		if b >= 0x80 {
			return errors.New("release pack checksum is not ASCII")
		}
	}
	checksum := strings.FieldsFunc(string(proof), pytext.IsSpace)
	digest := sha256.Sum256(pack)
	if len(checksum) != 2 || checksum[1] != name || !checksumDigest.MatchString(checksum[0]) ||
		hex.EncodeToString(digest[:]) != checksum[0] {
		return errors.New("release pack checksum does not match " + name)
	}
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return err
	}
	target := filepath.Join(directory, name)
	if err := os.WriteFile(target, pack, 0o644); err != nil {
		return err
	}
	return p.run(p.root, wippy, "publish", "--config", p.root, "--wapp", target, "--version", version)
}

func download(url string) ([]byte, error) {
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	idle := time.AfterFunc(stall, func() { cancel(errors.New("download stalled: " + url)) })
	defer idle.Stop()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return nil, errors.Join(err, context.Cause(ctx))
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return nil, fmt.Errorf("HTTP Error %s: %s", response.Status, url)
	}
	data, err := io.ReadAll(progress{response.Body, idle})
	if err != nil {
		return nil, errors.Join(err, context.Cause(ctx))
	}
	return data, nil
}

// progress restarts the stall timer on every read.
type progress struct {
	source io.Reader
	idle   *time.Timer
}

func (p progress) Read(buffer []byte) (int, error) {
	n, err := p.source.Read(buffer)
	p.idle.Reset(stall)
	return n, err
}
