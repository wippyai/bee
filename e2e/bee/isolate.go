package bee

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/wippyai/bee/e2e/term"
)

// A run directory lies inside the repository, whose path names the person who
// runs the harness, and Bee prints the paths it works in and the machine's
// name. The harness therefore runs in its own user, mount and host name
// namespaces, where the runs directory and the files a run uses are bound to
// neutral paths and the machine is named e2e. The files stay where they are.
const (
	neutralMount  = "/srv"
	neutralRoot   = neutralMount + "/e2e"
	neutralRuns   = neutralRoot + "/runs"
	neutralBinary = neutralRoot + "/bee"
	neutralHost   = "e2e"
	dockerSocket  = "/run/docker.sock"

	isolateEnv = "BEE_E2E_NAMESPACE"
	// hostEnv carries the host path of the runs directory into the namespace.
	hostEnv = "BEE_E2E_HOST_RUNS"
	// hostNameEnv carries the machine's own name into the namespace.
	hostNameEnv = "BEE_E2E_HOST_NAME"
	// planEnv carries the namespace's mounts into the stage that makes them.
	planEnv = "BEE_E2E_PLAN"
)

// Bind is a host file or folder a run uses under the neutral path
// /srv/e2e/Name, which the variable Env then names.
type Bind struct {
	Env, Source, Name string
}

type plan struct {
	Binds      []Bind
	RealPaths  bool
	HideDocker bool
}

// Option changes the namespace of a harness process.
type Option func(*plan)

// WithBind binds a host path to a neutral one and names it in a variable.
func WithBind(b Bind) Option { return func(p *plan) { p.Binds = append(p.Binds, b) } }

// WithRealPaths keeps every path the host's own, for a run another daemon of
// the host must reach the files of. The machine is still named e2e, and the
// person's home and names are hidden from recorded text.
func WithRealPaths() Option { return func(p *plan) { p.RealPaths = true } }

// WithoutDockerDaemon hides the Docker daemon's socket from the run.
func WithoutDockerDaemon() Option { return func(p *plan) { p.HideDocker = true } }

// Isolate re-executes this process inside the harness namespace and returns
// there; the calling process exits with the child's code. It is the first call
// of a program that runs Bee. BEE names the neutral path of binary inside.
func Isolate(binary string, options ...Option) error {
	switch os.Getenv(isolateEnv) {
	case "inside":
		return hideNames()
	case "mount":
		return mountAndEnter()
	}
	var p plan
	for _, option := range options {
		option(&p)
	}
	binary, err := resolveBinary(binary)
	if err != nil {
		return err
	}
	for i := range p.Binds {
		if p.Binds[i].Source, err = filepath.Abs(p.Binds[i].Source); err != nil {
			return err
		}
	}
	runs := filepath.Join(ModuleDir(), ".runs")
	if err := os.MkdirAll(runs, 0o755); err != nil {
		return err
	}
	host, err := os.Hostname()
	if err != nil {
		return err
	}
	encoded, err := json.Marshal(p)
	if err != nil {
		return err
	}
	cmd := exec.Command("/proc/self/exe", os.Args[1:]...)
	cmd.Args[0] = os.Args[0]
	cmd.Env = append(os.Environ(), isolateEnv+"=mount", planEnv+"="+string(encoded), hostEnv+"="+runs, hostNameEnv+"="+host, "BEE="+binary)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS | syscall.CLONE_NEWUTS,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: os.Getuid(), HostID: os.Getuid(), Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: os.Getgid(), HostID: os.Getgid(), Size: 1}},
		AmbientCaps: []uintptr{unix.CAP_SYS_ADMIN},
		Pdeathsig:   syscall.SIGKILL,
	}
	signals := make(chan os.Signal, 4)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM, syscall.SIGQUIT)
	// Pdeathsig follows the thread that starts the child.
	runtime.LockOSThread()
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start the harness namespace (the host must allow unprivileged user namespaces): %w", err)
	}
	go func() {
		for s := range signals {
			_ = cmd.Process.Signal(s)
		}
	}()
	err = cmd.Wait()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		os.Exit(exit.ExitCode())
	}
	if err != nil {
		return err
	}
	os.Exit(0)
	return nil
}

// mountAndEnter binds the neutral paths, names the machine, gives up the namespace's capability
// and executes this program again.
func mountAndEnter() error {
	// The exec takes the credentials of the calling thread.
	runtime.LockOSThread()
	var p plan
	if err := json.Unmarshal([]byte(os.Getenv(planEnv)), &p); err != nil {
		return fmt.Errorf("read the namespace plan: %w", err)
	}
	if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
		return fmt.Errorf("make the mounts private: %w", err)
	}
	env := []string{isolateEnv + "=inside"}
	set := map[string]bool{"BEE": true, isolateEnv: true, planEnv: true}
	if p.RealPaths {
		env = append(env, "BEE="+os.Getenv("BEE"))
		for _, b := range p.Binds {
			env, set[b.Env] = append(env, b.Env+"="+b.Source), true
		}
		env = append(env, realPathsEnv+"=1")
	} else {
		binds := append([]Bind{{Env: hostEnv, Source: os.Getenv(hostEnv), Name: "runs"}, {Env: "BEE", Source: os.Getenv("BEE"), Name: "bee"}}, p.Binds...)
		if err := mountNeutral(binds); err != nil {
			return err
		}
		env = append(env, "BEE="+neutralBinary)
		for _, b := range p.Binds {
			env, set[b.Env] = append(env, b.Env+"="+filepath.Join(neutralRoot, b.Name)), true
		}
	}
	if p.HideDocker {
		if err := unix.Mount("/dev/null", dockerSocket, "", unix.MS_BIND, ""); err != nil {
			return fmt.Errorf("hide the Docker socket: %w", err)
		}
	}
	if err := unix.Sethostname([]byte(neutralHost)); err != nil {
		return fmt.Errorf("name the machine: %w", err)
	}
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("drop the namespace capability: %w", err)
	}
	for _, kv := range os.Environ() {
		if name, _, _ := strings.Cut(kv, "="); !set[name] {
			env = append(env, kv)
		}
	}
	return syscall.Exec("/proc/self/exe", os.Args, env)
}

// mountNeutral binds every source under the neutral root.
func mountNeutral(binds []Bind) error {
	for _, b := range binds {
		if strings.HasPrefix(b.Source, neutralMount+"/") {
			return fmt.Errorf("%s lies under %s, which the harness mounts over", b.Source, neutralMount)
		}
	}
	// The sources are opened before the neutral mount hides what lies under it.
	if err := unix.Mount("tmpfs", neutralMount, "tmpfs", 0, "mode=0755"); err != nil {
		return fmt.Errorf("mount %s: %w", neutralMount, err)
	}
	for _, b := range binds {
		target := filepath.Join(neutralRoot, b.Name)
		info, err := os.Stat(b.Source)
		if err != nil {
			return err
		}
		if info.IsDir() {
			err = os.MkdirAll(target, 0o755)
		} else if err = os.MkdirAll(filepath.Dir(target), 0o755); err == nil {
			err = os.WriteFile(target, nil, 0o755)
		}
		if err != nil {
			return err
		}
		if err := unix.Mount(b.Source, target, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
			return fmt.Errorf("bind %s to %s: %w", b.Source, target, err)
		}
	}
	return nil
}

const realPathsEnv = "BEE_E2E_REAL_PATHS"

// hideNames keeps the person's home and names out of recorded text when the
// run shows the host's own paths.
func hideNames() error {
	if os.Getenv(realPathsEnv) == "" {
		return nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	term.Hide(home, filepath.Base(home), os.Getenv(hostNameEnv))
	return nil
}

func isolated() bool { return os.Getenv(isolateEnv) == "inside" }

// runsDir is where runs are created when no parent is named.
func runsDir() string {
	if isolated() && os.Getenv(realPathsEnv) == "" {
		return neutralRuns
	}
	return filepath.Join(ModuleDir(), ".runs")
}

// HostPath names, for a person outside the namespace, a path the harness uses
// inside it.
func HostPath(path string) string {
	if rest, ok := strings.CutPrefix(path, neutralRuns); ok && isolated() && os.Getenv(realPathsEnv) == "" {
		return os.Getenv(hostEnv) + rest
	}
	return path
}

// RunPath is the inverse of HostPath.
func RunPath(path string) string {
	if rest, ok := strings.CutPrefix(path, os.Getenv(hostEnv)); ok && isolated() && os.Getenv(realPathsEnv) == "" {
		return neutralRuns + rest
	}
	return path
}
