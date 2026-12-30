//go:build linux

// SPDX-License-Identifier: MIT

// The process guard keeps each shard's orphaned OS children attributable to
// that shard.

package runner

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"syscall"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
)

const guardRecord = ".wippy/process-guard.json"

type processRow struct {
	parent             int
	start, name, state string
}

// descendants names the processes below root, by identity that survives pid reuse.
func descendants(rows map[int]processRow, root int, excluded ...int) *pyjson.Object {
	found := map[int]bool{}
	frontier := map[int]bool{root: true}
	for len(frontier) > 0 {
		children := map[int]bool{}
		for pid, row := range rows {
			if frontier[row.parent] && !found[pid] && !slices.Contains(excluded, pid) && !(row.state == "Z" && row.parent == root) {
				children[pid], found[pid] = true, true
			}
		}
		frontier = children
	}
	pids := make([]int, 0, len(found))
	for pid := range found {
		pids = append(pids, pid)
	}
	slices.Sort(pids)
	out := pyjson.O()
	for _, pid := range pids {
		out.Set(fmt.Sprintf("os:%d:%s", pid, rows[pid].start), pyjson.O("source", "OS "+rows[pid].name))
	}
	return out
}

func gone(err error) bool { return errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ESRCH) }

// children lists the processes that any thread of parent started.
func children(parent int) ([]int, error) {
	tasks, err := os.ReadDir(fmt.Sprintf("/proc/%d/task", parent))
	if gone(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var found []int
	for _, task := range tasks {
		data, err := os.ReadFile(fmt.Sprintf("/proc/%d/task/%s/children", parent, task.Name()))
		if gone(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, field := range strings.Fields(string(data)) {
			pid, err := strconv.Atoi(field)
			if err != nil {
				return nil, err
			}
			found = append(found, pid)
		}
	}
	return found, nil
}

func processStat(pid int) (processRow, bool, error) {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if gone(err) {
		return processRow{}, false, nil
	}
	if err != nil {
		return processRow{}, false, err
	}
	_, after, _ := strings.Cut(string(data), "(")
	at := strings.LastIndexByte(after, ')')
	if at < 0 {
		return processRow{}, false, fmt.Errorf("unreadable stat of process %d", pid)
	}
	fields := strings.Fields(after[at+1:])
	if len(fields) < 20 {
		return processRow{}, false, fmt.Errorf("unreadable stat of process %d", pid)
	}
	parent, err := strconv.Atoi(fields[1])
	return processRow{parent: parent, start: fields[19], name: after[:at], state: fields[0]}, true, err
}

func snapshot(root int, excluded ...int) (*pyjson.Object, error) {
	rows := map[int]processRow{}
	visited := map[int]bool{}
	for _, pid := range excluded {
		visited[pid] = true
	}
	frontier := []int{root}
	for len(frontier) > 0 {
		var next []int
		for _, parent := range frontier {
			if visited[parent] {
				continue
			}
			visited[parent] = true
			found, err := children(parent)
			if err != nil {
				return nil, err
			}
			next = append(next, found...)
		}
		frontier = frontier[:0]
		for _, pid := range next {
			if visited[pid] {
				continue
			}
			row, present, err := processStat(pid)
			if err != nil {
				return nil, err
			}
			if present {
				rows[pid] = row
				frontier = append(frontier, pid)
			}
		}
	}
	return descendants(rows, root, excluded...), nil
}

func wait(pid int) (int, syscall.WaitStatus, error) {
	var status syscall.WaitStatus
	for {
		reaped, err := syscall.Wait4(pid, &status, 0, nil)
		if !errors.Is(err, syscall.EINTR) {
			return reaped, status, err
		}
	}
}

// guardRun adopts the command's orphans, waits for the command and fails the
// run when processes outlive it.
func guardRun(command []string) error {
	const subreaper = 36 // PR_SET_CHILD_SUBREAPER
	// Linux subreapers retain ownership when a spawned child's parent exits.
	if _, _, errno := syscall.RawSyscall(syscall.SYS_PRCTL, subreaper, 1, 0); errno != 0 {
		return fmt.Errorf("PR_SET_CHILD_SUBREAPER: %w", errno)
	}
	if err := os.WriteFile(guardRecord, []byte(pyjson.Dump(pyjson.O("pid", os.Getpid()), pyjson.Format{})), 0o644); err != nil {
		return err
	}
	path, err := exec.LookPath(command[0])
	if err != nil {
		return err
	}
	child, err := os.StartProcess(path, command, &os.ProcAttr{Files: []*os.File{os.Stdin, os.Stdout, os.Stderr}})
	if err != nil {
		return err
	}
	code := 0
	for {
		reaped, status, err := wait(-1)
		if err != nil {
			return err
		}
		if reaped == child.Pid {
			code = status.ExitStatus()
			if status.Signaled() {
				code = 256 - int(status.Signal())
			}
			break
		}
	}
	leaked, err := snapshot(os.Getpid())
	if err != nil {
		return err
	}
	if len(leaked.Keys()) > 0 {
		fmt.Println("Shard OS process leaks: " + pyjson.Dump(leaked, pyjson.Format{}))
		for _, identity := range leaked.Keys() {
			pid, err := strconv.Atoi(strings.Split(identity, ":")[1])
			if err != nil {
				return err
			}
			if err := syscall.Kill(pid, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
				return err
			}
		}
		for {
			if _, _, err := wait(-1); errors.Is(err, syscall.ECHILD) {
				break
			} else if err != nil {
				return err
			}
		}
		if code == 0 {
			code = 1
		}
	}
	if code != 0 {
		return &cli.Exit{Code: code}
	}
	return nil
}

// Guard runs `run COMMAND...` under the process guard, or `snapshot`, which
// prints the processes of the shard whose guard record lies in the working
// directory.
func Guard(args []string) error {
	switch {
	case len(args) == 1 && args[0] == "snapshot":
		data, err := os.ReadFile(guardRecord)
		if err != nil {
			return err
		}
		value, err := pyjson.Decode(data)
		if err != nil {
			return err
		}
		root, err := strconv.Atoi(fmt.Sprint(member(object(value), "pid")))
		if err != nil {
			return err
		}
		found, err := snapshot(root, os.Getpid())
		if err != nil {
			return err
		}
		fmt.Println(pyjson.Dump(found, pyjson.Format{}))
		return nil
	case len(args) > 1 && args[0] == "run":
		return guardRun(args[1:])
	}
	return cli.Usage("usage: process-guard snapshot | run COMMAND [ARG...]")
}
