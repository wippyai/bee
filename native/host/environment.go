// SPDX-License-Identifier: MIT

// Package host gives Bee's components a read-only view of nonsecret host
// facts: the running Bee executable, the home and working folders, the node's
// state directory, the names (never the values) of the environment variables, the identity of the
// machine's current boot, and the absolute path of an installed executable by
// its bare name. Drivers locate the harnesses installed on the machine through
// it, generated hooks call back into the same Bee instead of finding another
// one on PATH, and placement proves that a process of an earlier boot is gone.
// Its hostprocess Lua module reports whether a recorded process group still
// has members, so placement also proves that a child tree of the current boot
// is gone.
package host

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime/debug"
	"sort"
	"strings"

	"github.com/wippyai/runtime/api/boot"
	envapi "github.com/wippyai/runtime/api/env"
	"github.com/wippyai/runtime/api/registry"
	luaboot "github.com/wippyai/runtime/boot/components/runtime/lua"
)

// StorageID is the environment storage the host facts are read through.
const StorageID = "bee.harness.host:environment"

const projectRootEnv = "BEE_PROJECT_ROOT"

type hostResolver struct {
	lookPath         func(string) (string, error)
	homeDir          func() (string, error)
	getwd            func() (string, error)
	executable       func() (string, error)
	projectRoot      func() (string, bool)
	stateDir         func() string
	environmentNames func() []string
	buildInfo        func() (*debug.BuildInfo, bool)
	bootID           func() (string, error)
}

func systemHostResolver() hostResolver {
	return hostResolver{
		lookPath:         exec.LookPath,
		homeDir:          os.UserHomeDir,
		getwd:            os.Getwd,
		executable:       os.Executable,
		projectRoot:      func() (string, bool) { return os.LookupEnv(projectRootEnv) },
		stateDir:         AnnouncedState,
		environmentNames: systemEnvironmentNames,
		buildInfo:        debug.ReadBuildInfo,
		bootID:           systemBootID,
	}
}

// systemEnvironmentNames exposes only presence metadata, never values.
func systemEnvironmentNames() []string {
	names := make([]string, 0)
	for _, entry := range os.Environ() {
		if name, _, found := strings.Cut(entry, "="); found {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	return names
}

type hostEnvironment struct {
	resolver hostResolver
	facts    map[string]string
}

func newHostEnvironment(resolver hostResolver) (*hostEnvironment, error) {
	if resolver.lookPath == nil || resolver.homeDir == nil || resolver.getwd == nil || resolver.executable == nil {
		return nil, errors.New("host path resolver is incomplete")
	}
	home, err := resolver.homeDir()
	if err != nil {
		return nil, fmt.Errorf("resolve host home: %w", err)
	}
	cwd, err := resolver.getwd()
	if err != nil {
		return nil, fmt.Errorf("resolve host working directory: %w", err)
	}
	self, err := resolver.executable()
	if err != nil {
		return nil, fmt.Errorf("resolve Bee executable: %w", err)
	}
	for name, value := range map[string]string{"home": home, "cwd": cwd, "self": self} {
		if !filepath.IsAbs(value) {
			return nil, errors.New("host " + name + " must be an absolute path")
		}
	}
	projectRoot, err := resolveProjectRoot(cwd, resolver.projectRoot)
	if err != nil {
		return nil, err
	}
	announcedState := ""
	if resolver.stateDir != nil {
		announcedState = resolver.stateDir()
	}
	state, err := resolveStateDir(cwd, announcedState)
	if err != nil {
		return nil, err
	}
	names := []string{}
	if resolver.environmentNames != nil {
		names = resolver.environmentNames()
	}
	encodedNames, err := json.Marshal(names)
	if err != nil {
		return nil, fmt.Errorf("encode host environment names: %w", err)
	}
	facts := map[string]string{"home": home, "cwd": cwd, "self": self, "project_root": projectRoot, "state_dir": state, "environment_names": string(encodedNames)}
	if identity := resolvedBinaryIdentity(resolver.buildInfo); identity != "" {
		facts["binary_identity"] = identity
	}
	if resolver.bootID != nil {
		if boot, err := resolver.bootID(); err == nil && boot != "" {
			facts["boot_id"] = boot
		}
	}
	return &hostEnvironment{resolver: resolver, facts: facts}, nil
}

func resolveProjectRoot(cwd string, lookup func() (string, bool)) (string, error) {
	if lookup == nil {
		return cwd, nil
	}
	raw, set := lookup()
	if !set || raw == "" {
		return cwd, nil
	}
	if strings.TrimSpace(raw) != raw || strings.ContainsAny(raw, "\x00\r\n") {
		return "", errors.New("host project_root must be a clean absolute directory path")
	}
	if !filepath.IsAbs(raw) {
		return "", errors.New("host project_root must be an absolute path")
	}
	for _, part := range strings.Split(filepath.ToSlash(raw), "/") {
		if part == "." || part == ".." {
			return "", errors.New("host project_root must not contain traversal segments")
		}
	}
	cleaned := filepath.Clean(raw)
	if cleaned == filepath.Dir(cleaned) {
		return "", errors.New("host project_root must not be a filesystem root")
	}
	info, err := os.Lstat(cleaned)
	if err != nil {
		return "", fmt.Errorf("resolve host project_root: %w", err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return "", errors.New("host project_root must not be a symlink")
	}
	if !info.IsDir() {
		return "", errors.New("host project_root must be a directory")
	}
	canonical, err := filepath.EvalSymlinks(cleaned)
	if err != nil {
		return "", fmt.Errorf("canonicalize host project_root: %w", err)
	}
	if canonical != cleaned {
		return "", errors.New("host project_root must not traverse symlinks")
	}
	if !filepath.IsAbs(canonical) || canonical == filepath.Dir(canonical) {
		return "", errors.New("host project_root must be a non-root canonical absolute directory")
	}
	return canonical, nil
}

func resolvedBinaryIdentity(read func() (*debug.BuildInfo, bool)) string {
	if read == nil {
		return ""
	}
	info, ok := read()
	if !ok || info == nil {
		return ""
	}
	modules := make(map[string]string)
	for _, module := range append([]*debug.Module{&info.Main}, info.Deps...) {
		selected := module
		if module.Replace != nil {
			if module.Replace.Path != module.Path {
				continue
			}
			selected = module.Replace
		}
		if strings.HasPrefix(selected.Version, "v") {
			modules[module.Path] = selected.Version
		}
	}
	const nativeModule = "github.com/wippyai/bee/native"
	runtimeVersion := modules["github.com/wippyai/runtime"]
	nativeVersion := modules[nativeModule]
	if runtimeVersion == "" || nativeVersion == "" {
		return ""
	}
	encoded, err := json.Marshal(struct {
		NativeModule  string            `json:"native_module"`
		NativeVersion string            `json:"native_version"`
		NativeModules map[string]string `json:"native_modules"`
		RuntimeCommit string            `json:"runtime_commit"`
	}{nativeModule, nativeVersion, modules, runtimeVersion})
	if err != nil {
		return ""
	}
	return string(encoded)
}

func safeExecutableName(name string) bool {
	return name != "" && name != "." && name != ".." && !filepath.IsAbs(name) &&
		!strings.ContainsAny(name, `/\`) && !strings.Contains(name, "..")
}

func (storage *hostEnvironment) Get(_ context.Context, name string) (string, error) {
	if value, ok := storage.facts[name]; ok {
		return value, nil
	}
	if !safeExecutableName(name) {
		return "", envapi.ErrVariableNotFound
	}
	path, err := storage.resolver.lookPath(name)
	if err != nil || !filepath.IsAbs(path) {
		return "", envapi.ErrVariableNotFound
	}
	return path, nil
}

func (*hostEnvironment) Set(context.Context, string, string) error {
	return errors.New("host environment is read-only")
}

func (*hostEnvironment) Delete(context.Context, string) error {
	return errors.New("host environment is read-only")
}

func (storage *hostEnvironment) List(context.Context) (map[string]string, error) {
	values := make(map[string]string, len(storage.facts))
	for name, value := range storage.facts {
		values[name] = value
	}
	return values, nil
}

// Component registers the host environment storage and the process group
// module at boot.
type Component struct{}

// New returns the host environment component.
func New() *Component { return &Component{} }

// Name implements boot.Component.
func (*Component) Name() string { return "bee.host" }

// DependsOn implements boot.Component: the storage registers into the
// environment registry the env component creates, and the module into the
// Lua engine.
func (*Component) DependsOn() []string { return []string{"env", string(luaboot.EngineName)} }

// Load implements boot.Component: it registers the storage before the
// registry's environment variables are read.
func (*Component) Load(ctx context.Context) (context.Context, error) {
	environment := envapi.GetRegistry(ctx)
	if environment == nil {
		return ctx, errors.New("bee host: environment registry is unavailable")
	}
	code := luaboot.GetCodeManager(ctx)
	if code == nil {
		return ctx, errors.New("bee host: Lua code manager is unavailable")
	}
	storage, err := newHostEnvironment(systemHostResolver())
	if err != nil {
		return ctx, err
	}
	environment.RegisterStorage(registry.ParseID(StorageID), storage)
	return ctx, luaboot.AddModules(ctx, code, ProcessModule)
}

// Start implements boot.Component.
func (*Component) Start(context.Context) error { return nil }

// Stop implements boot.Component.
func (*Component) Stop(context.Context) error { return nil }

var _ boot.Component = (*Component)(nil)
