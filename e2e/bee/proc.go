package bee

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// exitBound is how long the processes of a stopped run have to exit.
const exitBound = 10 * time.Second

// Process is a live process that belongs to a run.
type Process struct {
	Pid     int
	Command string
}

// Describe lists processes for a failure message.
func Describe(list []Process) string {
	parts := make([]string, len(list))
	for i, p := range list {
		parts[i] = fmt.Sprintf("%d %q", p.Pid, p.Command)
	}
	return strings.Join(parts, ", ")
}

// Processes lists the live processes of the run: those that carry its
// environment, work inside its project or home, or execute something from
// them or from its stubs. A tool that only names the run directory is not one.
func (r *Run) Processes() ([]Process, error) {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil, err
	}
	inside := []string{r.Project, r.Home, r.BinDir}
	marks := [][]byte{[]byte("BEE_E2E_RUN=" + r.ID + "\x00"), []byte("HOME=" + r.Home + "\x00")}
	var found []Process
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || pid == os.Getpid() {
			continue
		}
		dir := "/proc/" + entry.Name()
		cwd, _ := os.Readlink(dir + "/cwd")
		cmdline, _ := os.ReadFile(dir + "/cmdline")
		environ, _ := os.ReadFile(dir + "/environ")
		member := slices.ContainsFunc(marks, func(mark []byte) bool { return bytes.Contains(environ, mark) }) ||
			slices.ContainsFunc(inside, func(dir string) bool {
				return cwd == dir || strings.HasPrefix(cwd, dir+"/") || bytes.Contains(cmdline, []byte(dir+"/"))
			})
		if !member {
			continue
		}
		stat, err := os.ReadFile(dir + "/stat")
		if err != nil || zombie(stat) {
			continue
		}
		found = append(found, Process{Pid: pid, Command: strings.TrimSpace(strings.ReplaceAll(string(cmdline), "\x00", " "))})
	}
	slices.SortFunc(found, func(a, b Process) int { return a.Pid - b.Pid })
	return found, nil
}

func zombie(stat []byte) bool {
	i := bytes.LastIndexByte(stat, ')')
	return i >= 0 && i+2 < len(stat) && stat[i+2] == 'Z'
}

// awaitExit blocks until pid exits or ctx expires.
func awaitExit(ctx context.Context, pid int) error {
	fd, err := unix.PidfdOpen(pid, 0)
	if errors.Is(err, unix.ESRCH) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("watch process %d: %w", pid, err)
	}
	defer unix.Close(fd)
	for {
		timeout := -1
		if deadline, ok := ctx.Deadline(); ok {
			timeout = max(int(time.Until(deadline).Milliseconds()), 0)
		}
		n, err := unix.Poll([]unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}, timeout)
		switch {
		case errors.Is(err, unix.EINTR):
			continue
		case err != nil:
			return err
		case n == 0:
			return context.DeadlineExceeded
		}
		return nil
	}
}

// AwaitExit blocks until the process exits or ctx expires.
func (r *Run) AwaitExit(ctx context.Context, p Process) error {
	if err := awaitExit(ctx, p.Pid); err != nil {
		return fmt.Errorf("process %s is running: %w", Describe([]Process{p}), err)
	}
	return nil
}

// Leftovers waits for the run's processes to exit and returns those that stay.
func (r *Run) Leftovers(ctx context.Context) ([]Process, error) {
	bounded, cancel := context.WithTimeout(ctx, exitBound)
	defer cancel()
	list, err := r.Processes()
	if err != nil {
		return nil, err
	}
	var stayed []Process
	for _, p := range list {
		if err := awaitExit(bounded, p.Pid); errors.Is(err, context.DeadlineExceeded) {
			stayed = append(stayed, p)
		} else if err != nil {
			return stayed, err
		}
	}
	return stayed, nil
}

func kill(list []Process) {
	for _, p := range list {
		_ = syscall.Kill(p.Pid, syscall.SIGKILL)
	}
}
