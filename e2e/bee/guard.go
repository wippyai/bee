package bee

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Limits bound what a run with a real agent CLI may use.
type Limits struct {
	// Agent is the only real CLI of the run.
	Agent string
	// Model is the model every agent window of the run names.
	Model string
	// Agents is the most agent windows alive at once.
	Agents int
	// MinAvailable is the memory the host keeps free, and MaxResident the
	// most one process of the run holds, both in bytes.
	MinAvailable, MaxResident int64
}

// guardEvery is how often a Guard reads the process table. Memory and process
// counts raise no event a program can wait on without privileges.
const guardEvery = time.Second

// Guard watches the processes of a run and kills all of them, and only them,
// when a limit is passed.
type Guard struct {
	run    *Run
	limits Limits
	stop   chan struct{}
	done   chan struct{}
	once   sync.Once

	mu       sync.Mutex
	breach   error
	highest  int64
	lowest   int64
	mostSeen int
}

// Guard starts watching the run.
func (r *Run) Guard(limits Limits) *Guard {
	g := &Guard{run: r, limits: limits, stop: make(chan struct{}), done: make(chan struct{})}
	go g.watch()
	return g
}

func (g *Guard) watch() {
	defer close(g.done)
	tick := time.NewTicker(guardEvery)
	defer tick.Stop()
	for {
		if err := g.look(); err != nil {
			g.mu.Lock()
			g.breach = err
			g.mu.Unlock()
			if list, listErr := g.run.tree(); listErr == nil {
				kill(list)
			}
			return
		}
		select {
		case <-g.stop:
			return
		case <-tick.C:
		}
	}
}

func (g *Guard) look() error {
	available, err := memAvailable()
	if err != nil {
		return err
	}
	list, err := g.run.tree()
	if err != nil {
		return err
	}
	windows, err := g.windows(list)
	if err != nil {
		return err
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.lowest == 0 || available < g.lowest {
		g.lowest = available
	}
	g.mostSeen = max(g.mostSeen, len(windows))
	if available < g.limits.MinAvailable {
		return fmt.Errorf("available memory is %d MB", available>>20)
	}
	for _, p := range list {
		resident := residentBytes(p.Pid)
		g.highest = max(g.highest, resident)
		if resident > g.limits.MaxResident {
			return fmt.Errorf("process %s holds %d MB", Describe([]Process{p}), resident>>20)
		}
		switch name := filepath.Base(executable(p.Pid)); name {
		case "claude", "codex", "opencode", "muse", "grok", "pi":
			return fmt.Errorf("a real %s runs: %s", name, Describe([]Process{p}))
		}
	}
	if len(windows) > g.limits.Agents {
		return fmt.Errorf("%d agent windows are alive: %s", len(windows), Describe(windows))
	}
	for _, p := range windows {
		if !namesModel(p.Command, g.limits.Model) {
			return fmt.Errorf("an agent runs without the model %s: %s", g.limits.Model, Describe([]Process{p}))
		}
	}
	return nil
}

// windows are the processes of the list that run the agent as a conversation:
// its own executable, not started by it, and not a probe.
func (g *Guard) windows(list []Process) ([]Process, error) {
	real, err := filepath.EvalSymlinks(g.limits.Agent)
	if err != nil {
		return nil, err
	}
	var found []Process
	for _, p := range list {
		if executable(p.Pid) != real || executable(parent(p.Pid)) == real {
			continue
		}
		args := strings.Fields(p.Command)
		probe := len(args) > 1 && slices.ContainsFunc(args[1:], func(arg string) bool {
			return arg == "--version" || arg == "--help" || arg == "help" || arg == "models" || arg == "changelog"
		})
		if !probe {
			found = append(found, p)
		}
	}
	return found, nil
}

// namesModel reports that a command line selects model.
func namesModel(command, model string) bool {
	args := strings.Fields(command)
	for i, arg := range args {
		if arg == "--model="+model || arg == "--model" && i+1 < len(args) && args[i+1] == model {
			return true
		}
	}
	return false
}

// Windows are the live processes that run the agent as a conversation.
func (g *Guard) Windows() ([]Process, error) {
	list, err := g.run.tree()
	if err != nil {
		return nil, err
	}
	return g.windows(list)
}

// Usage says what the guard saw.
func (g *Guard) Usage() string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return fmt.Sprintf("lowest available %d MB, largest process %d MB, most agent windows %d", g.lowest>>20, g.highest>>20, g.mostSeen)
}

// Stop ends the watch and returns the limit that was passed, if one was.
func (g *Guard) Stop() error {
	g.once.Do(func() { close(g.stop) })
	<-g.done
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.breach != nil {
		return errors.Join(errors.New("the guard stopped the run"), g.breach)
	}
	return nil
}

// tree is the processes of the run and everything they started.
func (r *Run) tree() ([]Process, error) {
	list, err := r.Processes()
	if err != nil {
		return nil, err
	}
	in := map[int]bool{}
	for _, p := range list {
		in[p.Pid] = true
	}
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil, err
	}
	parents := map[int]int{}
	for _, entry := range entries {
		if pid, err := strconv.Atoi(entry.Name()); err == nil {
			parents[pid] = parent(pid)
		}
	}
	for grew := true; grew; {
		grew = false
		for pid, from := range parents {
			if !in[pid] && in[from] && pid != os.Getpid() {
				command, _ := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid))
				list = append(list, Process{Pid: pid, Command: strings.TrimSpace(strings.ReplaceAll(string(command), "\x00", " "))})
				in[pid], grew = true, true
			}
		}
	}
	return list, nil
}

func executable(pid int) string {
	path, err := os.Readlink(fmt.Sprintf("/proc/%d/exe", pid))
	if err != nil {
		return ""
	}
	return path
}

func parent(pid int) int {
	stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0
	}
	i := bytes.LastIndexByte(stat, ')')
	if i < 0 {
		return 0
	}
	fields := strings.Fields(string(stat[i+1:]))
	if len(fields) < 2 {
		return 0
	}
	from, _ := strconv.Atoi(fields[1])
	return from
}

func residentBytes(pid int) int64 {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/statm", pid))
	if err != nil {
		return 0
	}
	fields := strings.Fields(string(data))
	if len(fields) < 2 {
		return 0
	}
	pages, _ := strconv.ParseInt(fields[1], 10, 64)
	return pages * int64(syscall.Getpagesize())
}

func memAvailable() (int64, error) {
	data, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return 0, err
	}
	for _, line := range strings.Split(string(data), "\n") {
		if rest, ok := strings.CutPrefix(line, "MemAvailable:"); ok {
			kb, err := strconv.ParseInt(strings.Fields(rest)[0], 10, 64)
			return kb << 10, err
		}
	}
	return 0, errors.New("the host reports no available memory")
}

// Confirm reads the command lines of the agent windows and reports
// how many there are, or the one that does not name the model.
func (g *Guard) Confirm() (int, error) {
	windows, err := g.Windows()
	if err != nil {
		return 0, err
	}
	for _, p := range windows {
		if !namesModel(p.Command, g.limits.Model) {
			return 0, fmt.Errorf("an agent runs without the model %s: %s", g.limits.Model, Describe([]Process{p}))
		}
	}
	return len(windows), nil
}
