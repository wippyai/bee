// SPDX-License-Identifier: MIT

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
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/composition"
	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
	"github.com/wippyai/bee/tools/internal/semver"
)

// platformCacheVersion is part of every pinned platform cache key; raising it
// retires all existing entries.
const platformCacheVersion = 2

// keyed lists what the application fingerprint covers beside the composition.
var keyed = []string{"tests/lua", "tests/.wippy.yaml", "tests/wippy.lock",
	"tools/go.mod", "tools/go.sum", "tools/cmd", "tools/internal",
	"Makefile", "wippy.yaml", "wippy.lock", ".wippy.yaml"}

// toolchainSources are the files that define the host tools, beside the pins:
// with them and the module sums they fingerprint the platform cache.
var toolchainSources = []string{"tools/internal/ci/toolchain.go", "tools/internal/ci/builder.go", "tools/go.sum", "native/go.sum"}

var target = regexp.MustCompile(`^(linux|darwin)/(amd64|arm64)$`)

// CI runs the CI steps of the repository at Root.
type CI struct {
	Root   string
	Stdout io.Writer
	// Run returns the trimmed standard output of a command.
	Run func(name string, args ...string) (string, error)
	// execute runs a command in a directory with the streams of this process.
	execute func(dir string, env []string, name string, args ...string) error
	// key replaces the application fingerprint.
	key func() (string, error)
}

// New runs CI steps of the repository at root.
func New(root string) *CI {
	c := &CI{Root: root, Stdout: os.Stdout, execute: execute}
	c.Run = c.output
	return c
}

func (c *CI) output(name string, args ...string) (string, error) {
	command := exec.Command(name, args...)
	command.Dir, command.Stderr = c.Root, os.Stderr
	out, err := command.Output()
	if err != nil {
		return "", fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return pytext.Strip(string(out)), nil
}

// execute runs a command in dir with the streams of this process.
func execute(dir string, env []string, name string, args ...string) error {
	command := exec.Command(name, args...)
	command.Dir, command.Env = dir, env
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	if err := command.Run(); err != nil {
		return fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return nil
}

func (c *CI) path(name string) string { return filepath.Join(c.Root, name) }

func (c *CI) record() string   { return c.path(".wippy/prepared.json") }
func (c *CI) prepared() string { return c.path(".wippy/prepared.tar") }

func (c *CI) manifest() (*pyjson.Object, error) { return readObject(c.path("wippy.build.json")) }

// fingerprint hashes extra, then every path relative to the root with its
// content, in path order.
func (c *CI) fingerprint(names []string, extra string) (string, error) {
	names = slices.Clone(names)
	slices.SortFunc(names, func(a, b string) int { return slices.Compare(strings.Split(a, "/"), strings.Split(b, "/")) })
	digest := sha256.New()
	digest.Write([]byte(extra))
	for _, name := range slices.Compact(names) {
		data, err := os.ReadFile(c.path(name))
		if err != nil {
			return "", err
		}
		digest.Write([]byte(name + "\x00"))
		digest.Write(data)
		digest.Write([]byte{0})
	}
	return fmt.Sprintf("%x", digest.Sum(nil)), nil
}

// applicationFiles are the tracked files the prepared application depends on.
func (c *CI) applicationFiles() ([]string, error) {
	args := append([]string{"ls-files"}, composition.Sources()...)
	listing, err := c.Run("git", append(args, keyed...)...)
	if err != nil {
		return nil, err
	}
	var files []string
	for _, name := range pytext.Lines(listing, false) {
		if info, err := os.Stat(c.path(name)); err == nil && info.Mode().IsRegular() {
			files = append(files, name)
		}
	}
	return files, nil
}

// ApplicationKey fingerprints the prepared application's inputs.
func (c *CI) ApplicationKey() (string, error) {
	if c.key != nil {
		return c.key()
	}
	files, err := c.applicationFiles()
	if err != nil {
		return "", err
	}
	manifest, err := c.manifest()
	if err != nil {
		return "", err
	}
	module := field(manifest, "application", "module")
	packs, _ := field(manifest, "application", "packs").([]any)
	for i, pack := range packs {
		if pyjson.Equal(field(pack, "module"), module) {
			kept := pyjson.O()
			for _, key := range pack.(*pyjson.Object).Keys() {
				if key != "sha256" {
					value, _ := pack.(*pyjson.Object).Get(key)
					kept.Set(key, value)
				}
			}
			packs[i] = kept
		}
	}
	return c.fingerprint(files, pyjson.Dump(manifest, compact))
}

type output struct{ name, value string }

// ToolsOutputs are the cache keys and paths of a release target. An empty build
// host is the machine this runs on.
func (c *CI) ToolsOutputs(release, buildHost string) ([]output, error) {
	manifest, err := c.manifest()
	if err != nil {
		return nil, err
	}
	var platform *pyjson.Object
	key := ""
	builder, err := c.Run("make", "--no-print-directory", "builder-version")
	if err != nil {
		return nil, err
	}
	if buildHost == "" {
		if key, err = c.Run("make", "--no-print-directory", "tools-key"); err != nil {
			return nil, err
		}
		if platform, err = platformInputs(host); err != nil {
			return nil, err
		}
	} else {
		goos, goarch, _ := strings.Cut(buildHost, "/")
		level := ""
		if goarch == "amd64" {
			level = "v1"
		}
		platform = pyjson.O("GOOS", goos, "GOARCH", goarch, "GOAMD64", level,
			"GOARM", "", "CGO_ENABLED", "1", "CC", "gcc", "CXX", "g++")
		value, err := inputs(manifest, builder, platform)
		if err != nil {
			return nil, err
		}
		key = contentKey(value)
	}
	targets := release
	if strings.HasPrefix(release, "darwin/") {
		targets = "darwin/amd64+arm64"
	}
	bundle, err := c.fingerprint(toolchainSources, key+targets)
	if err != nil {
		return nil, err
	}
	system := map[string]string{"linux": "Linux", "darwin": "macOS"}[textField(platform, "GOOS")]
	architecture := map[string]string{"amd64": "x64", "arm64": "arm64"}[textField(platform, "GOARCH")]
	if system == "" || architecture == "" {
		return nil, errors.New("unsupported build host " + buildHost)
	}
	distro := ""
	if system == "Linux" {
		distro = "-ubuntu24"
		if architecture == "arm64" {
			distro += "-arm64"
		}
	}
	goVersion := textField(manifest, "runtime", "go")
	prefix := "setup-go-v" + strconv.Itoa(platformCacheVersion) + "-" + system + "-" + architecture + distro + "-go-" + goVersion + "-"
	goCache := filepath.Join(userHome(), ".cache/go-build")
	if system == "macOS" {
		goCache = filepath.Join(userHome(), "Library/Caches/go-build")
	}
	lua, err := inputs(manifest, builder, pyjson.O())
	if err != nil {
		return nil, err
	}
	luaKey := contentKey(lua)
	application, err := c.ApplicationKey()
	if err != nil {
		return nil, err
	}
	return []output{
		{"go", goVersion}, {"tools-key", key}, {"lua-key", luaKey}, {"application-key", application},
		{"tools-path", filepath.Join(cacheHome(), "bee-tools", key)},
		{"lua-path", filepath.Join(cacheHome(), "bee-lua", luaKey)},
		{"cache-key", prefix + bundle}, {"cache-prefix", prefix},
		{"go-path", filepath.Join(userHome(), "go/pkg/mod") + "\n" + goCache},
	}, nil
}

func requiredEnv(name string) (string, error) {
	value, present := os.LookupEnv(name)
	if !present {
		return "", errors.New(name + " is not set")
	}
	return value, nil
}

func appendTo(path string, lines ...string) error {
	file, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	for _, line := range lines {
		if _, err := fmt.Fprintln(file, line); err != nil {
			file.Close()
			return err
		}
	}
	return file.Close()
}

func (c *CI) planWarm() error {
	repository, err := requiredEnv("GITHUB_REPOSITORY")
	if err != nil {
		return err
	}
	listing, err := c.Run("gh", "api", "--paginate", "--slurp", "repos/"+repository+"/actions/caches?key=setup-go-&per_page=100")
	if err != nil {
		return err
	}
	pages, err := pyjson.Decode([]byte(listing))
	if err != nil {
		return err
	}
	reference, err := requiredEnv("GITHUB_REF")
	if err != nil {
		return err
	}
	available := map[string]bool{}
	list, _ := pages.([]any)
	for _, page := range list {
		items, _ := field(page, "actions_caches").([]any)
		for _, item := range items {
			if ref := textField(item, "ref"); ref == "refs/heads/main" || ref == reference {
				available[textField(item, "key")] = true
			}
		}
	}
	missing := []any{}
	if os.Getenv("GITHUB_EVENT_NAME") != "pull_request" {
		for _, row := range [][3]string{{"linux", "amd64", "ubuntu-24.04"}, {"darwin", "arm64", "macos-26"}} {
			platform := row[0] + "/" + row[1]
			outputs, err := c.ToolsOutputs(platform, platform)
			if err != nil {
				return err
			}
			if !available[value(outputs, "cache-key")] {
				missing = append(missing, pyjson.O("goos", row[0], "goarch", row[1], "runner", row[2]))
			}
		}
	}
	destination, err := requiredEnv("GITHUB_OUTPUT")
	if err != nil {
		return err
	}
	if err := appendTo(destination, "matrix="+pyjson.Dump(pyjson.O("include", missing), pyjson.Format{}),
		"required="+strconv.FormatBool(len(missing) > 0)); err != nil {
		return err
	}
	fmt.Fprintln(c.Stdout, "Platforms needing pinned cache warmup: "+pyjson.Dump(missing, pyjson.Format{}))
	return nil
}

func value(outputs []output, name string) string {
	for _, o := range outputs {
		if o.name == name {
			return o.value
		}
	}
	return ""
}

func (c *CI) recordInputs() error {
	key, err := c.ApplicationKey()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(c.record()), 0o755); err != nil {
		return err
	}
	return os.WriteFile(c.record(), []byte(pyjson.Dump(pyjson.O("source_fingerprint", key), pyjson.Format{})), 0o644)
}

var exported = []string{".wippy/release-module", ".wippy/vendor", ".wippy/lua-cache",
	".wippy/cache", ".wippy/prepared.json", "tests/.wippy/composition", "tests/.wippy/vendor",
	"tests/lua", "dist/bee.wapp", "wippy.build.json",
	"wippy.build.packed.json", "src/env/identity/_index.yaml"}

func (c *CI) export() error {
	if err := os.MkdirAll(filepath.Dir(c.prepared()), 0o755); err != nil {
		return err
	}
	return writeArchive(c.prepared(), ".wippy/cache/application.tar", func(a *archive) error {
		for _, name := range exported {
			source := c.path(name)
			if cache, set := os.LookupEnv("LUA_CACHE"); set && name == ".wippy/lua-cache" {
				source = cache
				if !filepath.IsAbs(source) {
					source = c.path(source)
				}
			}
			if _, err := os.Stat(source); err != nil {
				continue
			}
			if err := a.add(source, name); err != nil {
				return err
			}
		}
		return nil
	})
}

var profileNames = []string{"strict", "nonstrict", "fixtures"}

func resolved(path string) string {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return path
	}
	if target, err := filepath.EvalSymlinks(absolute); err == nil {
		return target
	}
	return absolute
}

func (c *CI) mergeProfiles() error {
	directory := c.path(".wippy/profiles")
	expected, err := c.ApplicationKey()
	if err != nil {
		return err
	}
	for _, profile := range profileNames {
		data, err := member(filepath.Join(directory, profile+".tar"), ".wippy/profile.json")
		if err != nil {
			return err
		}
		record, err := pyjson.Decode(data)
		if err != nil {
			return err
		}
		if !pyjson.Equal(record, pyjson.O("profile", profile, "source_fingerprint", expected)) {
			return errors.New("profile checks do not match current inputs: " + profile)
		}
	}
	for _, profile := range profileNames {
		if err := extract(filepath.Join(directory, profile+".tar"), c.Root); err != nil {
			return err
		}
	}
	cache, err := requiredEnv("LUA_CACHE")
	if err != nil {
		return err
	}
	if !filepath.IsAbs(cache) {
		cache = c.path(cache)
	}
	extracted := c.path(".wippy/lua-cache")
	if resolved(extracted) != resolved(cache) {
		if err := fsutil.Merge(extracted, cache); err != nil {
			return err
		}
		if err := os.RemoveAll(extracted); err != nil {
			return err
		}
	}
	fmt.Fprintln(c.Stdout, "Merged strict, non-strict and fixture checks for "+expected)
	return nil
}

func (c *CI) importPrepared() error {
	data, err := member(c.prepared(), ".wippy/prepared.json")
	if err != nil {
		return err
	}
	decoded, err := pyjson.Decode(data)
	if err != nil {
		return err
	}
	record, ok := decoded.(*pyjson.Object)
	if !ok {
		return errors.New("prepared record is not an object")
	}
	key, err := c.ApplicationKey()
	if err != nil {
		return err
	}
	if textField(record, "source_fingerprint") != key {
		return errors.New("prepared application does not match current source inputs")
	}
	if err := extract(c.prepared(), c.Root); err != nil {
		return err
	}
	if key, err = c.ApplicationKey(); err != nil {
		return err
	}
	record.Set("consumer_fingerprint", key)
	if err := os.WriteFile(c.record(), []byte(pyjson.Dump(record, pyjson.Format{})), 0o644); err != nil {
		return err
	}
	environment := os.Getenv("GITHUB_ENV")
	if environment == "" {
		return nil
	}
	identity, err := readObject(c.path("src/env/identity/_index.yaml"))
	if err != nil {
		return err
	}
	entries, _ := field(identity, "entries").([]any)
	for _, entry := range entries {
		if textField(entry, "name") == "binary_identity" {
			return appendTo(environment, "REVISION="+textField(entry, "data", "source_revision"))
		}
	}
	return errors.New("prepared identity has no binary_identity entry")
}

func (c *CI) requireCI() error {
	sha, err := c.Run("git", "rev-parse", "HEAD")
	if err != nil {
		return err
	}
	repository, err := requiredEnv("GITHUB_REPOSITORY")
	if err != nil {
		return err
	}
	list := func(path, member string) ([]any, error) {
		reply, err := c.Run("gh", "api", path)
		if err != nil {
			return nil, err
		}
		decoded, err := pyjson.Decode([]byte(reply))
		if err != nil {
			return nil, err
		}
		items, ok := field(decoded, member).([]any)
		if !ok {
			return nil, errors.New("reply has no " + member)
		}
		return items, nil
	}
	runs, err := list("repos/"+repository+"/actions/workflows/ci.yml/runs?head_sha="+sha+"&per_page=100", "workflow_runs")
	if err != nil {
		return err
	}
	// Filtered by SHA, since GitHub's status filter lags completed runs.
	// Main CI is the release gate; manual dispatches prove the same path, and
	// tag publication comes from main.
	branch := environmentOr("CI_PROOF_BRANCH", "main")
	newest := int64(-1)
	for _, item := range runs {
		event := textField(item, "event")
		if textField(item, "head_sha") != sha || textField(item, "head_branch") != branch ||
			event != "push" && event != "workflow_dispatch" || textField(item, "conclusion") != "success" {
			continue
		}
		id, err := strconv.ParseInt(fmt.Sprint(field(item, "id")), 10, 64)
		if err != nil {
			return err
		}
		newest = max(newest, id)
	}
	if newest < 0 {
		return errors.New("no successful ci.yml run on " + branch + " at exact SHA " + sha)
	}
	artifacts, err := list(fmt.Sprintf("repos/%s/actions/runs/%d/artifacts?per_page=100", repository, newest), "artifacts")
	if err != nil {
		return err
	}
	key, err := c.ApplicationKey()
	if err != nil {
		return err
	}
	name := "bee-application-" + key
	if !slices.ContainsFunc(artifacts, func(item any) bool {
		return textField(item, "name") == name && field(item, "expired") != true
	}) {
		return errors.New("successful CI has no retained prepared application: " + name)
	}
	fmt.Fprintf(c.Stdout, "Accepted ci.yml run %d on %s at %s\n", newest, branch, sha)
	destination, err := requiredEnv("GITHUB_OUTPUT")
	if err != nil {
		return err
	}
	return appendTo(destination, fmt.Sprintf("run-id=%d", newest), "artifact="+name)
}

func releaseTargets(release string) []string {
	if strings.HasPrefix(release, "darwin/") {
		return []string{"darwin/arm64", "darwin/amd64"}
	}
	return []string{release}
}

func (c *CI) warm(release string) error {
	manifest, err := c.manifest()
	if err != nil {
		return err
	}
	directory := c.path(".wippy/warm")
	if err := os.Mkdir(directory, 0o755); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	for name, source := range map[string]string{"go.mod": "wippy.go.mod", "go.sum": "wippy.go.sum"} {
		if err := fsutil.CopyFile(c.path(".wippy/bin/"+source), filepath.Join(directory, name)); err != nil {
			return err
		}
	}
	packages := []string{textField(manifest, "runtime", "module") + "/cmd/app"}
	natives, _ := field(manifest, "native").([]any)
	for _, row := range natives {
		packages = append(packages, textField(row, "package"))
	}
	slices.Sort(packages)
	packages = slices.Compact(packages)
	list, _ := field(manifest, "runtime", "tags").([]any)
	var tags []string
	for _, tag := range list {
		tags = append(tags, fmt.Sprint(tag))
	}
	for _, selected := range releaseTargets(release) {
		goos, goarch, _ := strings.Cut(selected, "/")
		env := append(os.Environ(), "GOOS="+goos, "GOARCH="+goarch, "CGO_ENABLED=1")
		args := append([]string{"build", "-mod=readonly", "-trimpath", "-buildvcs=false", "-tags", strings.Join(tags, ",")}, packages...)
		if err := c.execute(directory, env, "go", args...); err != nil {
			return err
		}
	}
	if strings.HasPrefix(release, "darwin/") {
		return nil
	}
	// The boot and suite jobs compile the runner with cgo, as the Makefile does.
	env := append(os.Environ(), "GOWORK=off", "CGO_ENABLED=1")
	return c.execute(c.path("tools"), env, "go", "build", "-o", os.DevNull, "./cmd/beetest")
}

// checksum writes the SHA-256 of source to path, naming the file it is published as.
func checksum(source, path, name string) error {
	digest, err := fsutil.Digest(source)
	if err != nil {
		return err
	}
	return os.WriteFile(path, []byte(digest+"  "+name+"\n"), 0o644)
}

// Package archives the built binary and records the checksums of the archive and
// of the pack it embeds.
func (c *CI) Package(release, version string) error {
	if !target.MatchString(release) {
		return errors.New("unsupported release target")
	}
	name := strings.ReplaceAll(release, "/", "-")
	archive := "bee-" + name + ".tar.gz"
	if err := execute(c.Root, os.Environ(), "./.wippy/bin/wippy-builder", "package", "dist/bee", "-o", "dist/"+archive); err != nil {
		return err
	}
	pack := c.path("dist/bee.wapp")
	wapp := "bee-" + version + ".wapp"
	if err := checksum(pack, c.path("dist/bee-"+name+".wapp.sha256"), wapp); err != nil {
		return err
	}
	if err := checksum(c.path("dist/"+archive), c.path("dist/"+archive+".sha256"), archive); err != nil {
		return err
	}
	if name != "linux-amd64" {
		return nil
	}
	if err := fsutil.CopyFile(pack, c.path("dist/"+wapp)); err != nil {
		return err
	}
	return checksum(pack, c.path("dist/"+wapp+".sha256"), wapp)
}

// VerifyRelease requires every platform binary to embed the release pack.
func (c *CI) VerifyRelease() error {
	directory := c.path("dist")
	proofs, err := filepath.Glob(filepath.Join(directory, "bee-*.wapp.sha256"))
	if err != nil {
		return err
	}
	if len(proofs) != 5 {
		return errors.New("release needs the pack checksum and all four platform pack proofs")
	}
	for _, proof := range proofs {
		data, err := pytext.ReadText(proof)
		if err != nil {
			return err
		}
		words := strings.FieldsFunc(data, pytext.IsSpace)
		if len(words) != 2 {
			return errors.New("release pack proof is malformed: " + filepath.Base(proof))
		}
		digest := ""
		if words[1] == filepath.Base(words[1]) {
			if digest, err = fsutil.Digest(filepath.Join(directory, words[1])); err != nil {
				return err
			}
		}
		if digest != words[0] {
			return errors.New("embedded release pack checksum mismatch: " + filepath.Base(proof))
		}
	}
	return nil
}

func (c *CI) publish(version string) error {
	if !semver.Valid(version) {
		return errors.New("invalid release version")
	}
	var assets []string
	for _, pattern := range []string{"*.tar.gz", "*.tar.gz.sha256", "*.wapp"} {
		found, err := filepath.Glob(c.path("dist/" + pattern))
		if err != nil {
			return err
		}
		slices.Sort(found)
		assets = append(assets, found...)
	}
	assets = append(assets, c.path("dist/bee-"+version+".wapp.sha256"))
	repository, err := requiredEnv("GITHUB_REPOSITORY")
	if err != nil {
		return err
	}
	args := append([]string{"release", "create", "v" + version, "--repo", repository,
		"--title", "Bee " + version, "--generate-notes", "--latest"}, assets...)
	return execute(c.Root, os.Environ(), "gh", args...)
}

func (c *CI) rosetta() error {
	probe := []string{"-x86_64", "/usr/bin/uname", "-m"}
	if exec.Command("/usr/bin/arch", probe...).Run() != nil {
		if err := execute(c.Root, os.Environ(), "sudo", "/usr/sbin/softwareupdate", "--install-rosetta", "--agree-to-license"); err != nil {
			return err
		}
	}
	return execute(c.Root, os.Environ(), "/usr/bin/arch", probe...)
}

func (c *CI) gate() error {
	reply, err := requiredEnv("CHECK_RESULTS")
	if err != nil {
		return err
	}
	decoded, err := pyjson.Decode([]byte(reply))
	if err != nil {
		return err
	}
	results, ok := decoded.(*pyjson.Object)
	if !ok {
		return errors.New("CHECK_RESULTS is not an object")
	}
	failed := false
	for _, name := range results.Keys() {
		check, _ := results.Get(name)
		result := textField(check, "result")
		fmt.Fprintln(c.Stdout, name, result)
		optional := name == "warm" && result == "skipped" && os.Getenv("WARM_REQUIRED") == "false"
		failed = failed || result != "success" && !optional
	}
	if failed {
		return errors.New("a required check failed, was cancelled, or was skipped")
	}
	return nil
}

var commands = map[string]func(c *CI, target, version string) error{
	"application-key": func(c *CI, _, _ string) error {
		key, err := c.ApplicationKey()
		if err == nil {
			fmt.Fprintln(c.Stdout, key)
		}
		return err
	},
	"tools-outputs": func(c *CI, release, _ string) error {
		outputs, err := c.ToolsOutputs(release, "")
		for _, o := range outputs {
			if strings.Contains(o.value, "\n") {
				fmt.Fprintf(c.Stdout, "%s<<BEE_OUTPUT\n%s\nBEE_OUTPUT\n", o.name, o.value)
			} else {
				fmt.Fprintf(c.Stdout, "%s=%s\n", o.name, o.value)
			}
		}
		return err
	},
	"record-inputs":  func(c *CI, _, _ string) error { return c.recordInputs() },
	"export":         func(c *CI, _, _ string) error { return c.export() },
	"import":         func(c *CI, _, _ string) error { return c.importPrepared() },
	"merge-profiles": func(c *CI, _, _ string) error { return c.mergeProfiles() },
	"require-ci":     func(c *CI, _, _ string) error { return c.requireCI() },
	"warm":           func(c *CI, release, _ string) error { return c.warm(release) },
	"package":        func(c *CI, release, version string) error { return c.Package(release, version) },
	"gate":           func(c *CI, _, _ string) error { return c.gate() },
	"plan-warm":      func(c *CI, _, _ string) error { return c.planWarm() },
	"verify-release": func(c *CI, _, _ string) error { return c.VerifyRelease() },
	"publish":        func(c *CI, _, version string) error { return c.publish(version) },
	"rosetta":        func(c *CI, _, _ string) error { return c.rosetta() },
}

// Command runs one CI step in the repository of the working directory.
func Command(args []string) error {
	usage := func() error {
		names := make([]string, 0, len(commands))
		for name := range commands {
			names = append(names, name)
		}
		slices.Sort(names)
		return cli.Usage("usage: ci <%s> [--target OS/ARCH] [--version VERSION]", strings.Join(names, "|"))
	}
	if len(args) == 0 {
		return usage()
	}
	command, known := commands[args[0]]
	flags := flag.NewFlagSet("ci", flag.ContinueOnError)
	release := flags.String("target", "linux/amd64", "release target")
	version := flags.String("version", "0.2.0-dev", "release version")
	if err := flags.Parse(args[1:]); err != nil {
		return &cli.Exit{Code: 2}
	}
	if !known || flags.NArg() > 0 {
		return usage()
	}
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	return command(New(root), *release, *version)
}
