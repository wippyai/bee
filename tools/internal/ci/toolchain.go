// SPDX-License-Identifier: MIT

// Package ci builds the pinned toolchain, fingerprints CI inputs, prepares the
// release application and verifies release artifacts.
package ci

import (
	"crypto/sha256"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"syscall"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/identity"
	"github.com/wippyai/bee/tools/internal/pyjson"
)

var compact = pyjson.Format{SortKeys: true, Compact: true}

func readObject(path string) (*pyjson.Object, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	value, err := pyjson.Decode(data)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	object, ok := value.(*pyjson.Object)
	if !ok {
		return nil, errors.New(path + " is not a JSON object")
	}
	return object, nil
}

func field(value any, path ...string) any {
	for _, key := range path {
		object, _ := value.(*pyjson.Object)
		value, _ = object.Get(key)
	}
	return value
}

func textField(value any, path ...string) string {
	text, _ := field(value, path...).(string)
	return text
}

// inputs identifies a toolchain build, which is independent of application packs
// and release versions.
func inputs(manifest *pyjson.Object, builder string, platform *pyjson.Object) (*pyjson.Object, error) {
	pinned, present := manifest.Get("runtime")
	if !present {
		return nil, errors.New("manifest has no runtime")
	}
	native, present := manifest.Get("native")
	if !present {
		native = []any{}
	}
	return pyjson.O("runtime", pinned, "native", native, "builder", builder, "platform", platform), nil
}

func contentKey(value *pyjson.Object) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(pyjson.Dump(value, compact))))
}

type machine struct{ goos, goarch string }

var host = machine{runtime.GOOS, runtime.GOARCH}

func environmentOr(name, fallback string) string {
	if value, present := os.LookupEnv(name); present {
		return value
	}
	return fallback
}

// platformInputs describes the host that builds the tools, whatever target GOOS
// and GOARCH select.
func platformInputs(on machine) (*pyjson.Object, error) {
	if on.goos != "linux" && on.goos != "darwin" || on.goarch != "amd64" && on.goarch != "arm64" {
		return nil, fmt.Errorf("unsupported build host %s/%s", on.goos, on.goarch)
	}
	level := ""
	if on.goarch == "amd64" {
		level = environmentOr("GOAMD64", "v1")
	}
	return pyjson.O("GOOS", on.goos, "GOARCH", on.goarch, "GOAMD64", level, "GOARM", "", "CGO_ENABLED", "1",
		"CC", environmentOr("CC", "gcc"), "CXX", environmentOr("CXX", "g++")), nil
}

// importPrebuilt copies a toolchain exported beside its marker into target, when
// the marker matches the pins.
func importPrebuilt(source, target string, value *pyjson.Object, key string) (bool, error) {
	marker := filepath.Join(source, "bee-tools.json")
	if _, err := os.Stat(marker); err != nil {
		return false, nil
	}
	record, err := readObject(marker)
	if err != nil {
		return false, err
	}
	if textField(record, "key") != key || !pyjson.Equal(field(record, "inputs"), value) {
		return false, nil
	}
	artifacts, _ := field(record, "artifacts").(*pyjson.Object)
	for _, name := range []string{"wippy", "wippy-builder", "wippy.go.mod", "wippy.go.sum", "wippy.provenance.json"} {
		if _, present := artifacts.Get(name); !present {
			return false, errors.New("prebuilt toolchain export is incomplete")
		}
	}
	for _, name := range artifacts.Keys() {
		digest, err := fsutil.Digest(filepath.Join(source, name))
		if err != nil {
			return false, err
		}
		if name != filepath.Base(name) || digest != textField(artifacts, name) {
			return false, errors.New("prebuilt toolchain artifact mismatch: " + name)
		}
	}
	provenance, err := readObject(filepath.Join(source, "wippy.provenance.json"))
	if err != nil {
		return false, err
	}
	goMod, err := os.ReadFile(filepath.Join(source, "wippy.go.mod"))
	if err != nil {
		return false, err
	}
	schema, _ := provenance.Get("schema")
	if textField(provenance, "mode") != "toolchain" || !pyjson.Equal(schema, 1) ||
		!pyjson.Equal(field(provenance, "manifest", "runtime"), field(value, "runtime")) ||
		!pyjson.Equal(field(provenance, "manifest", "native"), field(value, "native")) ||
		fmt.Sprintf("%x", sha256.Sum256(goMod)) != textField(provenance, "artifacts", "go.mod") {
		return false, errors.New("prebuilt toolchain provenance does not match pins")
	}
	if _, err := identity.Generate(value, provenance, goMod, "0.0.0", "prebuilt"); err != nil {
		return false, err
	}
	for _, name := range artifacts.Keys() {
		if err := fsutil.CopyFile(filepath.Join(source, name), filepath.Join(target, name)); err != nil {
			return false, err
		}
	}
	return true, writeJSON(filepath.Join(target, "inputs.json"), value)
}

func writeJSON(path string, value any) error {
	return os.WriteFile(path, []byte(pyjson.Dump(value, pyjson.Format{Indent: 2})+"\n"), 0o644)
}

func writeMarker(binaries string, value *pyjson.Object, key string) error {
	marker := filepath.Join(binaries, "bee-tools.json")
	existing := pyjson.O()
	if _, err := os.Stat(marker); err == nil {
		if existing, err = readObject(marker); err != nil {
			return err
		}
	}
	// Cache links are immutable, so only an export of another toolchain hashes.
	artifacts := field(existing, "artifacts")
	if textField(existing, "key") != key || !pyjson.Equal(field(existing, "inputs"), value) {
		entries, err := os.ReadDir(binaries)
		if err != nil {
			return err
		}
		hashed := pyjson.O()
		for _, entry := range entries {
			path := filepath.Join(binaries, entry.Name())
			if info, err := os.Stat(path); err != nil || !info.Mode().IsRegular() || entry.Name() == "bee-tools.json" {
				continue
			}
			digest, err := fsutil.Digest(path)
			if err != nil {
				return err
			}
			hashed.Set(entry.Name(), digest)
		}
		artifacts = hashed
	}
	return writeJSON(marker, pyjson.O("key", key, "inputs", value, "artifacts", artifacts))
}

type toolchain struct {
	stdout io.Writer
	on     machine
	// run executes one build command with the build environment.
	run  func(env []string, name string, args ...string) error
	look func(name string) (string, error)
}

func runWith(env []string, name string, args ...string) error {
	command := exec.Command(name, args...)
	command.Env = env
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	return command.Run()
}

// Toolchain builds the pinned toolchain once and links it into any Bee worktree.
func Toolchain(args []string) error {
	return toolchain{stdout: os.Stdout, on: host, run: runWith, look: exec.LookPath}.command(args)
}

func (t toolchain) command(args []string) error {
	flags := flag.NewFlagSet("toolchain", flag.ContinueOnError)
	manifestPath := flags.String("manifest", "", "build manifest")
	builder := flags.String("builder", "", "builder version")
	bin := flags.String("bin", ".wippy/bin", "directory the tools are linked into")
	keyOnly := flags.Bool("key", false, "print the content key")
	if err := flags.Parse(args); err != nil {
		return &cli.Exit{Code: 2}
	}
	if *manifestPath == "" || *builder == "" || flags.NArg() > 0 {
		return cli.Usage("usage: toolchain --manifest FILE --builder VERSION [--bin DIR] [--key]")
	}
	manifest, err := readObject(*manifestPath)
	if err != nil {
		return err
	}
	platform, err := platformInputs(t.on)
	if err != nil {
		return err
	}
	environment := append(os.Environ(), "GOWORK=off", "GOTOOLCHAIN=go"+textField(manifest, "runtime", "go"), "CGO_ENABLED=1")
	for _, name := range platform.Keys() {
		environment = append(environment, name+"="+textField(platform, name))
	}
	value, err := inputs(manifest, *builder, platform)
	if err != nil {
		return err
	}
	key := contentKey(value)
	if *keyOnly {
		fmt.Fprintln(t.stdout, key)
		return nil
	}
	cache := filepath.Join(cacheHome(), "bee-tools")
	if err := os.MkdirAll(cache, 0o755); err != nil {
		return err
	}
	target := filepath.Join(cache, key)
	lock, err := os.OpenFile(filepath.Join(cache, key+".lock"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	if _, err := os.Stat(target); err != nil {
		if err := t.build(cache, target, *bin, *manifestPath, *builder, value, key, environment); err != nil {
			return err
		}
	}
	if err := link(target, *bin); err != nil {
		return err
	}
	if err := writeMarker(*bin, value, key); err != nil {
		return err
	}
	fmt.Fprintf(t.stdout, "tools: %s (%s)\n", key, target)
	return nil
}

func (t toolchain) build(cache, target, bin, manifestPath, builder string, value *pyjson.Object, key string, environment []string) error {
	fmt.Fprintln(t.stdout, "tools: building "+key)
	stage, err := os.MkdirTemp(cache, key+".")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	binaries, scratch := filepath.Join(stage, "bin"), filepath.Join(stage, "scratch")
	for _, directory := range []string{binaries, scratch} {
		if err := os.Mkdir(directory, 0o755); err != nil {
			return err
		}
	}
	env := append(slices.Clone(environment), "GOBIN="+binaries, "TMPDIR="+scratch, "GOFLAGS=-p=2", "GOMAXPROCS=2")
	imported, err := importPrebuilt(bin, binaries, value, key)
	if err != nil {
		return err
	}
	if imported {
		fmt.Fprintln(t.stdout, "tools: imported verified prebuilt "+key)
	} else {
		if _, err := t.look("go"); err != nil {
			return errors.New("toolchain cache miss: transfer verified .wippy/bin or install pinned Go")
		}
		if err := t.run(env, "go", "install", "github.com/wippyai/builder/cmd/wippy-builder@"+builder); err != nil {
			return err
		}
		manifest, err := filepath.Abs(manifestPath)
		if err != nil {
			return err
		}
		if err := t.run(env, filepath.Join(binaries, "wippy-builder"), "toolchain", manifest,
			"-o", filepath.Join(binaries, "wippy")); err != nil {
			return err
		}
	}
	if err := writeJSON(filepath.Join(binaries, "inputs.json"), value); err != nil {
		return err
	}
	return os.Rename(binaries, target)
}

// link points every artifact of the cached toolchain from the worktree.
func link(target, bin string) error {
	if err := os.MkdirAll(bin, 0o755); err != nil {
		return err
	}
	artifacts, err := os.ReadDir(target)
	if err != nil {
		return err
	}
	for _, artifact := range artifacts {
		if artifact.Name() == "inputs.json" {
			continue
		}
		from, at := filepath.Join(target, artifact.Name()), filepath.Join(bin, artifact.Name())
		if info, err := os.Lstat(at); err == nil && info.Mode()&os.ModeSymlink != 0 {
			resolved, err := filepath.EvalSymlinks(at)
			wanted, _ := filepath.EvalSymlinks(from)
			if err == nil && resolved == wanted {
				continue
			}
		}
		pending := at + ".link"
		if err := os.Remove(pending); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if err := os.Symlink(from, pending); err != nil {
			return err
		}
		if err := os.Rename(pending, at); err != nil {
			return err
		}
	}
	return nil
}

func userHome() string {
	home, _ := os.UserHomeDir()
	return home
}

func cacheHome() string { return environmentOr("XDG_CACHE_HOME", filepath.Join(userHome(), ".cache")) }
