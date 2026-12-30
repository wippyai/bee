// SPDX-License-Identifier: MIT

package pin

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

const (
	nativeModule = "github.com/wippyai/bee/native"
	localFile    = "wippy.build.local.json"
)

func head(repository string) (string, error) {
	return git(os.Environ(), "-C", repository, "rev-parse", "HEAD")
}

// moduleVersion is the Go module version of a commit, fetched from the local
// checkouts through git URL rewrites.
func moduleVersion(module, revision, runtime, repository string) (string, error) {
	command := exec.Command("go", "list", "-m", "-json", module+"@"+revision)
	command.Dir = repository
	command.Env = append(os.Environ(), "GOWORK=off", "GOPROXY=direct", "GOFLAGS=-mod=mod",
		"GONOSUMDB=github.com/wippyai/runtime,github.com/wippyai/bee",
		"GOPRIVATE=github.com/wippyai/runtime,github.com/wippyai/bee",
		"GIT_CONFIG_COUNT=2",
		"GIT_CONFIG_KEY_0=url.file://"+runtime+".insteadOf", "GIT_CONFIG_VALUE_0=https://github.com/wippyai/runtime",
		"GIT_CONFIG_KEY_1=url.file://"+repository+".insteadOf", "GIT_CONFIG_VALUE_1=https://github.com/wippyai/bee")
	out, err := command.Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return "", fmt.Errorf("go list %s@%s: %w: %s", module, revision, err, exit.Stderr)
		}
		return "", err
	}
	var listed struct{ Version string }
	if err := json.Unmarshal(out, &listed); err != nil {
		return "", err
	}
	if listed.Version == "" {
		return "", errors.New("go list reports no version for " + module)
	}
	return listed.Version, nil
}

// pinned is the release manifest pinned to local commits.
func pinned(release *pyjson.Object, runtimeVersion, nativeVersion string) (*pyjson.Object, error) {
	manifest := pyjson.Clone(release).(*pyjson.Object)
	runtime, err := object(manifest, "runtime")
	if err != nil {
		return nil, err
	}
	runtime.Set("version", runtimeVersion)
	if _, present := manifest.Get("native"); present {
		entries, err := objects(manifest, "native")
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			if module, _ := entry.Get("module"); module == nativeModule {
				entry.Set("version", nativeVersion)
			}
		}
	}
	return manifest, nil
}

// Local writes wippy.build.local.json: wippy.build.json with the runtime pinned
// to the HEAD of the given checkout and the native host to the HEAD of the
// given repository. The file is rewritten only when its content changes, so
// make does not rebuild the toolchain for an unchanged pin.
func Local(args []string) error {
	if len(args) < 2 {
		return errors.New("local-manifest needs the runtime checkout and this repository")
	}
	runtime, err := filepath.Abs(args[0])
	if err != nil {
		return err
	}
	repository, err := filepath.Abs(args[1])
	if err != nil {
		return err
	}
	release, _, err := readManifest(manifestFile)
	if err != nil {
		return err
	}
	runtimeHead, err := head(runtime)
	if err != nil {
		return err
	}
	nativeHead, err := head(repository)
	if err != nil {
		return err
	}
	nativeVersion, err := moduleVersion(nativeModule, nativeHead, runtime, repository)
	if err != nil {
		return err
	}
	manifest, err := pinned(release, runtimeHead, nativeVersion)
	if err != nil {
		return err
	}
	content := pyjson.Dump(manifest, pyjson.Format{Indent: 2}) + "\n"
	existing, err := os.ReadFile(localFile)
	if errors.Is(err, os.ErrNotExist) || (err == nil && string(existing) != content) {
		err = os.WriteFile(localFile, []byte(content), 0o644)
	}
	return err
}
