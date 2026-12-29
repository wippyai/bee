package bee

import (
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
)

// A run directory lies inside the repository, whose path names the person who
// runs the harness, and Bee prints the paths it works in and the machine's
// name. The harness therefore runs in its own user, mount and host name
// namespaces, where the runs directory and the binary under test are bound to
// neutral paths and the machine is named e2e. The files stay where they are.
const (
	neutralMount  = "/srv"
	neutralRoot   = neutralMount + "/e2e"
	neutralRuns   = neutralRoot + "/runs"
	neutralBinary = neutralRoot + "/bee"
	neutralHost   = "e2e"

	isolateEnv = "BEE_E2E_NAMESPACE"
	// hostEnv carries the host path of the runs directory into the namespace.
	hostEnv = "BEE_E2E_HOST_RUNS"
	// hostNameEnv carries the machine's own name into the namespace.
	hostNameEnv = "BEE_E2E_HOST_NAME"
)

// Isolate re-executes this process inside the harness namespace and returns
// there; the calling process exits with the child's code. It is the first call
// of a program that runs Bee. BEE names the neutral path of binary inside.
func Isolate(binary string) error {
	switch os.Getenv(isolateEnv) {
	case "inside":
		return nil
	case "mount":
		return mountAndEnter()
	}
	binary, err := resolveBinary(binary)
	if err != nil {
		return err
	}
	runs := filepath.Join(ModuleDir(), ".runs")
	if err := os.MkdirAll(runs, 0o755); err != nil {
		return err
	}
	host, err := os.Hostname()
	if err != nil {
		return err
	}
	cmd := exec.Command("/proc/self/exe", os.Args[1:]...)
	cmd.Args[0] = os.Args[0]
	cmd.Env = append(os.Environ(), isolateEnv+"=mount", hostEnv+"="+runs, hostNameEnv+"="+host, "BEE="+binary)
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
	binary := os.Getenv("BEE")
	if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
		return fmt.Errorf("make the mounts private: %w", err)
	}
	for _, source := range []string{os.Getenv(hostEnv), binary} {
		if strings.HasPrefix(source, neutralMount+"/") {
			return fmt.Errorf("%s lies under %s, which the harness mounts over", source, neutralMount)
		}
	}
	if err := unix.Mount("tmpfs", neutralMount, "tmpfs", 0, "mode=0755"); err != nil {
		return fmt.Errorf("mount %s: %w", neutralMount, err)
	}
	if err := os.MkdirAll(neutralRuns, 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(neutralBinary, nil, 0o755); err != nil {
		return err
	}
	for source, target := range map[string]string{os.Getenv(hostEnv): neutralRuns, binary: neutralBinary} {
		if err := unix.Mount(source, target, "", unix.MS_BIND|unix.MS_REC, ""); err != nil {
			return fmt.Errorf("bind %s to %s: %w", source, target, err)
		}
	}
	if err := unix.Sethostname([]byte(neutralHost)); err != nil {
		return fmt.Errorf("name the machine: %w", err)
	}
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("drop the namespace capability: %w", err)
	}
	env := []string{isolateEnv + "=inside", "BEE=" + neutralBinary}
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, isolateEnv+"=") && !strings.HasPrefix(kv, "BEE=") {
			env = append(env, kv)
		}
	}
	return syscall.Exec("/proc/self/exe", os.Args, env)
}

func isolated() bool { return os.Getenv(isolateEnv) == "inside" }

// runsDir is where runs are created when no parent is named.
func runsDir() string {
	if isolated() {
		return neutralRuns
	}
	return filepath.Join(ModuleDir(), ".runs")
}

// HostPath names, for a person outside the namespace, a path the harness uses
// inside it.
func HostPath(path string) string {
	if rest, ok := strings.CutPrefix(path, neutralRuns); ok && isolated() {
		return os.Getenv(hostEnv) + rest
	}
	return path
}

// RunPath is the inverse of HostPath.
func RunPath(path string) string {
	if rest, ok := strings.CutPrefix(path, os.Getenv(hostEnv)); ok && isolated() {
		return neutralRuns + rest
	}
	return path
}
