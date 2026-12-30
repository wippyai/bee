// SPDX-License-Identifier: MIT

// The release builder is the pinned builder with a CI adapter built over it,
// without editing its module cache. The overlay adds persistent,
// fingerprint-checked Lua cache preparation and an export/import boundary for
// the generated module. Native builds retain pack checksum checks, readonly Go
// compilation, all three fresh-state seed checks, licenses, provenance, and the
// upstream package verifier. The upstream source hash makes a builder pin change
// fail closed until this adapter is reviewed.

package ci

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
)

const upstreamHash = "819c26b64d336c0e62ea9bfee8b4173316648b43a75545d5d3f407e0651445ea"

const (
	exportSource = `
	if destination := os.Getenv("BEE_RELEASE_EXPORT"); destination != "" {
		cache := os.Getenv("BEE_RELEASE_LUA_CACHE")
		seedDigest, _, seedErr := writeLuaCacheSeed(cache, filepath.Join(source, "lua-cache.seed"))
		if seedErr != nil { return seedErr }
		if seedDigest == "" { return fmt.Errorf("CI application preparation produced no Lua seed") }
		generated, generateErr := GenerateWithLuaCacheSeed(manifest, seedDigest)
		if generateErr != nil { return generateErr }
		if err = atomicWrite(filepath.Join(source, "main.go"), generated, 0644); err != nil { return err }
		return os.CopyFS(destination, os.DirFS(source))
	}
	binary :=`
	resolveSource = `
	source := os.Getenv("BEE_RELEASE_SOURCE")
	if source == "" {
		source, err = prepareModule(stage, manifest, inputs, toolchain, env)
		if err != nil { return err }
		if err = prepareDependencies(source, env, manifest); err != nil { return err }
	}
`
	verifySeed = `
	if !toolchain {
		if os.Getenv("BEE_RELEASE_SOURCE") == "" { return fmt.Errorf("compile requires the CI prepared module") }
		if err = verifyLuaCacheSeed(stage, binary, env); err != nil { return err }
	}
`
)

func span(source, from, to string) (int, int, error) {
	start := strings.Index(source, from)
	if start < 0 {
		return 0, 0, errors.New("pinned builder build.go lacks " + from)
	}
	length := strings.Index(source[start:], to)
	if length < 0 {
		return 0, 0, errors.New("pinned builder build.go lacks " + to)
	}
	return start, start + length, nil
}

// adapt patches the upstream build.go it was reviewed against.
func adapt(source, hash string) (string, error) {
	if fmt.Sprintf("%x", sha256.Sum256([]byte(source))) != hash {
		return "", errors.New("pinned builder build.go changed; review the release adapter")
	}
	start, end, err := span(source, "\tsource, err := prepareModule(", "\tbinary :=")
	if err != nil {
		return "", err
	}
	source = source[:start] + resolveSource + source[end:]
	source = strings.ReplaceAll(source, "\tbinary :=", exportSource)
	start, end, err = span(source, "\tif !toolchain {\n\t\tvalidationState :=", "\treturn exportBuild(")
	if err != nil {
		return "", err
	}
	return source[:start] + verifySeed + source[end:], nil
}

const adapterSource = "tools/internal/ci/builder.go"

// makeWritable lets the copy of a read-only module directory be removed.
func makeWritable(directory string) error {
	return filepath.WalkDir(directory, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || !entry.IsDir() {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		return os.Chmod(path, info.Mode().Perm()|0o200)
	})
}

// releaseBuilder builds .wippy/bin/bee-release-builder unless the built one
// matches this adapter, the builder pin and the machine.
func releaseBuilder(root string) error {
	c := New(root)
	pin, err := c.Run("make", "--no-print-directory", "builder-version")
	if err != nil {
		return err
	}
	adapter, err := os.ReadFile(c.path(adapterSource))
	if err != nil {
		return err
	}
	fingerprint := fmt.Sprintf("%x", sha256.Sum256([]byte(string(adapter)+pin+runtime.GOOS+runtime.GOARCH)))
	binary := c.path(".wippy/bin/bee-release-builder")
	marker := binary + ".fingerprint"
	if info, err := os.Stat(binary); err == nil && info.Mode().IsRegular() {
		if recorded, err := os.ReadFile(marker); err == nil && string(recorded) == fingerprint {
			return nil
		}
	}
	reply, err := c.Run("go", "mod", "download", "-json", "github.com/wippyai/builder@"+pin)
	if err != nil {
		return err
	}
	module, err := pyjson.Decode([]byte(reply))
	if err != nil {
		return err
	}
	directory := c.path(".wippy/release-builder-source")
	if _, err := os.Stat(directory); err == nil {
		// Go module directories are read-only; the copied workspace keeps modes.
		if err := makeWritable(directory); err != nil {
			return err
		}
		if err := os.RemoveAll(directory); err != nil {
			return err
		}
	}
	if err := fsutil.CopyTree(textField(module, "Dir"), directory, fsutil.CopyFile); err != nil {
		return err
	}
	original := filepath.Join(directory, "internal/assemble/build.go")
	overlayDirectory := c.path(".wippy/release-overlay")
	if err := os.MkdirAll(overlayDirectory, 0o755); err != nil {
		return err
	}
	source, err := os.ReadFile(original)
	if err != nil {
		return err
	}
	patched, err := adapt(string(source), upstreamHash)
	if err != nil {
		return err
	}
	replacement := filepath.Join(overlayDirectory, "build.go")
	if err := os.WriteFile(replacement, []byte(patched), 0o644); err != nil {
		return err
	}
	overlay := filepath.Join(overlayDirectory, "overlay.json")
	if err := writeJSON(overlay, pyjson.O("Replace", pyjson.O(original, replacement))); err != nil {
		return err
	}
	// The adapter runs on the host even when its child go build targets Intel.
	reply, err = c.Run("go", "env", "-json", "GOHOSTOS", "GOHOSTARCH")
	if err != nil {
		return err
	}
	host, err := pyjson.Decode([]byte(reply))
	if err != nil {
		return err
	}
	env := append(os.Environ(), "GOOS="+textField(host, "GOHOSTOS"), "GOARCH="+textField(host, "GOHOSTARCH"), "CGO_ENABLED=0")
	if err := execute(directory, env, "go", "build", "-mod=readonly", "-trimpath", "-buildvcs=false",
		"-overlay", overlay, "-ldflags",
		"-X github.com/wippyai/builder/internal/assemble.buildRevision="+pin+"+bee-ci-adapter",
		"-o", binary, "./cmd/wippy-builder"); err != nil {
		return err
	}
	return os.WriteFile(marker, []byte(fingerprint), 0o644)
}

// ReleaseBuilder builds the release builder of the working directory.
func ReleaseBuilder([]string) error {
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	return releaseBuilder(root)
}
