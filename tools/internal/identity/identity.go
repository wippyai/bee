// SPDX-License-Identifier: MIT

// Package identity writes the Bee pack identity from the pinned toolchain's
// resolved modules.
package identity

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
	"github.com/wippyai/bee/tools/internal/semver"
)

const native = "github.com/wippyai/bee/native"

var (
	revisionDeclaration = regexp.MustCompile(`\bStateFormatRevision\s*=\s*(\d+)`)
	rowDeclaration      = regexp.MustCompile(`\bStateWriterRow\s*=\s*"([^"]+)"`)
	comment             = regexp.MustCompile(`//[^\n]*`)
	replacement         = regexp.MustCompile(`(?m)^\s*replace\b`)
	fullCommit          = regexp.MustCompile(`^[0-9a-f]{40}$`)
)

// stateFormat is the state format revision and writer row, as the native host
// declares them.
func stateFormat(root string) (int, string, error) {
	source, err := pytext.ReadText(filepath.Join(root, "native/host/state_format.go"))
	if err != nil {
		return 0, "", err
	}
	revision := revisionDeclaration.FindStringSubmatch(source)
	row := rowDeclaration.FindStringSubmatch(source)
	if revision == nil || row == nil {
		return 0, "", errors.New("the native host does not declare the state format")
	}
	number, err := strconv.Atoi(revision[1])
	return number, row[1], err
}

func member(value any, path ...string) (any, error) {
	for _, key := range path {
		object, _ := value.(*pyjson.Object)
		next, present := object.Get(key)
		if !present {
			return nil, fmt.Errorf("missing member %q", key)
		}
		value = next
	}
	return value, nil
}

func text(value any, path ...string) (string, error) {
	found, err := member(value, path...)
	if err != nil {
		return "", err
	}
	s, ok := found.(string)
	if !ok {
		return "", fmt.Errorf("member %q is not a string", strings.Join(path, "."))
	}
	return s, nil
}

// generate builds the binary identity entry from verified resolved versions.
func generate(manifest, provenance *pyjson.Object, goMod []byte, version, revision string) (*pyjson.Object, error) {
	if !semver.Valid(version) {
		return nil, errors.New("pack version must be a semantic version")
	}
	schema, _ := provenance.Get("schema")
	mode, _ := provenance.Get("mode")
	recorded, _ := provenance.Get("manifest")
	record, _ := recorded.(*pyjson.Object)
	pinnedRuntime, err := member(manifest, "runtime")
	if err != nil {
		return nil, err
	}
	pinnedNative, err := member(manifest, "native")
	if err != nil {
		return nil, err
	}
	recordedRuntime, _ := record.Get("runtime")
	recordedNative, _ := record.Get("native")
	if !pyjson.Equal(schema, 1) || mode != "toolchain" ||
		!pyjson.Equal(recordedRuntime, pinnedRuntime) || !pyjson.Equal(recordedNative, pinnedNative) {
		return nil, errors.New("toolchain provenance does not match the runtime and native pins")
	}
	digest, err := text(provenance, "artifacts", "go.mod")
	if err != nil {
		return nil, err
	}
	if sum := sha256.Sum256(goMod); hex.EncodeToString(sum[:]) != digest {
		return nil, errors.New("resolved go.mod does not match toolchain provenance")
	}
	if !utf8.Valid(goMod) {
		return nil, errors.New("resolved go.mod is not UTF-8 text")
	}
	source := comment.ReplaceAllString(string(goMod), "")
	if replacement.MatchString(source) {
		return nil, errors.New("module replacements do not provide a release binary identity")
	}
	modules := map[string]string{}
	requiring := false
	for _, line := range pytext.Lines(source, false) {
		words := strings.FieldsFunc(line, pytext.IsSpace)
		switch {
		case slices.Equal(words, []string{"require", "("}):
			requiring = true
		case slices.Equal(words, []string{")"}):
			requiring = false
		case requiring && len(words) == 2:
			modules[words[0]] = words[1]
		case len(words) == 3 && words[0] == "require":
			modules[words[1]] = words[2]
		}
	}
	rows, _ := pinnedNative.([]any)
	var packages []string
	for _, row := range rows {
		module, err := text(row, "module")
		if err != nil {
			return nil, err
		}
		packages = append(packages, module)
	}
	slices.Sort(packages)
	packages = slices.Compact(packages)
	runtimeModule, err := text(manifest, "runtime", "module")
	if err != nil {
		return nil, err
	}
	unresolved := !slices.Contains(packages, native)
	for _, name := range append(slices.Clone(packages), runtimeModule) {
		if _, resolved := modules[name]; !resolved {
			unresolved = true
		}
	}
	if unresolved {
		return nil, errors.New("toolchain does not resolve all pinned modules")
	}
	runtimePin, err := text(manifest, "runtime", "version")
	if err != nil {
		return nil, err
	}
	resolved := modules[runtimeModule]
	if fullCommit.MatchString(runtimePin) && !strings.HasSuffix(resolved, "-"+runtimePin[:12]) {
		return nil, errors.New("resolved runtime does not match the pinned commit")
	}
	components := []any{}
	for _, name := range packages {
		components = append(components, pyjson.O("package", name, "version", modules[name]))
	}
	return pyjson.O("name", "binary_identity", "kind", "registry.entry",
		"meta", pyjson.O("type", "bee.binary_identity"),
		"data", pyjson.O("version", version, "build", revision, "source", "https://github.com/wippyai/bee",
			"source_revision", revision, "runtime", "https://github.com/wippyai/runtime",
			"runtime_commit", resolved, "native", native,
			"native_version", modules[native], "website", "https://bee.wippy.ai",
			"native_components", components)), nil
}

func readObject(path string) (*pyjson.Object, error) {
	var data []byte
	var err error
	if path == "-" {
		data, err = io.ReadAll(os.Stdin)
	} else {
		data, err = os.ReadFile(path)
	}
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

// Command writes src/env/identity/_index.yaml under the working directory.
// With --check it verifies the toolchain against the manifest and writes
// nothing.
func Command(args []string) error {
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	flags := flag.NewFlagSet("binary-identity", flag.ContinueOnError)
	manifestPath := flags.String("manifest", filepath.Join(root, "wippy.build.json"), "build manifest, - for standard input")
	toolchain := flags.String("toolchain", filepath.Join(root, ".wippy/bin/wippy"), "pinned toolchain executable")
	version := flags.String("version", "", "pack version")
	revision := flags.String("revision", "", "source revision")
	check := flags.Bool("check", false, "verify only")
	if err := flags.Parse(args); err != nil {
		return &cli.Exit{Code: 2}
	}
	given := false
	flags.Visit(func(f *flag.Flag) { given = given || f.Name == "version" })
	if !given || flags.NArg() > 0 {
		return cli.Usage("usage: binary-identity [--manifest FILE] [--toolchain FILE] --version VERSION [--revision REVISION] [--check]")
	}
	manifest, err := readObject(*manifestPath)
	if err != nil {
		return err
	}
	provenance, err := readObject(*toolchain + ".provenance.json")
	if err != nil {
		return err
	}
	goMod, err := os.ReadFile(*toolchain + ".go.mod")
	if err != nil {
		return err
	}
	if *revision == "" {
		if *revision, err = head(root); err != nil {
			return err
		}
	}
	entry, err := generate(manifest, provenance, goMod, *version, *revision)
	if err != nil || *check {
		return err
	}
	return write(root, entry, *version, *revision)
}

// head is the commit of the source tree, or unknown outside a repository.
func head(root string) (string, error) {
	if _, err := os.Stat(filepath.Join(root, ".git")); err != nil {
		return "unknown", nil
	}
	command := exec.Command("git", "rev-parse", "HEAD")
	command.Dir = root
	out, err := command.Output()
	if err != nil {
		return "", fmt.Errorf("git rev-parse HEAD: %w", err)
	}
	return pytext.Strip(string(out)), nil
}

func write(root string, entry *pyjson.Object, version, revision string) error {
	target := filepath.Join(root, "src/env/identity/_index.yaml")
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	format, row, err := stateFormat(root)
	if err != nil {
		return err
	}
	quote := func(s string) string { return pyjson.Dump(s, pyjson.Format{}) }
	writer := pyjson.O("name", "state_writer_version", "kind", "library.lua",
		"source", "return {version = "+quote(version)+", build = "+quote(revision)+
			", format_revision = "+strconv.Itoa(format)+", row = "+quote(row)+"}")
	content := pyjson.Dump(pyjson.O("version", "1.0", "namespace", "bee.env.identity",
		"entries", []any{entry, writer}), pyjson.Format{Indent: 2}) + "\n"
	existing, err := os.ReadFile(target)
	if errors.Is(err, os.ErrNotExist) || (err == nil && pytext.Universal(string(existing)) != content) {
		err = os.WriteFile(target, []byte(content), 0o644)
	}
	if err != nil {
		return err
	}
	runtimeCommit, _ := text(entry, "data", "runtime_commit")
	nativeVersion, _ := text(entry, "data", "native_version")
	fmt.Printf("bee.binary_identity: runtime %s, native %s\n", runtimeCommit, nativeVersion)
	return nil
}
