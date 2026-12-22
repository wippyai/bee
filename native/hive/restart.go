// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"sync"
	"time"

	"github.com/fsnotify/fsnotify"
)

const pollInterval = time.Second

// networkChanged reports whether the hive on disk differs from applied in what
// a running node cannot change in place: the secret, the address other
// machines reach it at, or the existence of a hive at all.
func networkChanged(applied *Hive, current *Hive) bool {
	if current == nil {
		return false
	}
	return applied == nil || applied.Secret != current.Secret || applied.Advertise != current.Advertise
}

// hiveWatch restarts the bee when the machine's hive changes under it. The
// runtime binds its cluster transport at start, so a joined hive reaches a
// running bee through a clean restart: the bee stops, then starts again
// as the same command in the same folder, and displays reconnect.
type hiveWatch struct {
	dir       string
	applied   *Hive
	interrupt func()
	// renamed runs with the hive record whenever it changes without needing a
	// restart.
	renamed func(*Hive)
	// newWatcher and pollInterval let tests inject watcher failures and fast ticks.
	newWatcher   func() (*fsnotify.Watcher, error)
	pollInterval time.Duration

	restart bool
	mu      sync.Mutex
	stop    context.CancelFunc
	done    sync.WaitGroup
}

// start watches the machine's hive directory so changes to the hive file reach
// the bee as file events, falling back to periodic reads if the OS cannot
// allocate a file watcher.
func (w *hiveWatch) start() error {
	if err := os.MkdirAll(w.dir, 0o700); err != nil {
		return err
	}
	makeWatcher := w.newWatcher
	if makeWatcher == nil {
		makeWatcher = fsnotify.NewWatcher
	}
	watcher, err := makeWatcher()
	if err == nil {
		if addErr := watcher.Add(w.dir); addErr != nil {
			_ = watcher.Close()
			watcher = nil
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	w.stop = cancel
	w.done.Add(1)
	if watcher != nil {
		go func() {
			defer w.done.Done()
			defer func() { _ = watcher.Close() }()
			w.run(ctx, watcher.Events)
		}()
		return nil
	}
	interval := w.pollInterval
	if interval <= 0 {
		interval = pollInterval
	}
	go func() {
		defer w.done.Done()
		w.runPoll(ctx, interval)
	}()
	return nil
}

func (w *hiveWatch) runPoll(ctx context.Context, interval time.Duration) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	seen := w.applied
	for {
		current, err := ReadHive(w.dir)
		if err == nil && !reflect.DeepEqual(current, seen) {
			seen = current
			if w.apply(current) {
				return
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (w *hiveWatch) close() {
	if w.stop != nil {
		w.stop()
	}
	w.done.Wait()
}

// restartRequested reports whether the watch asked the bee to stop for a restart.
func (w *hiveWatch) restartRequested() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.restart
}

// run compares the hive file with the hive the bee runs, once for a change
// made before the watch began and again for every event on the file, and acts
// on each content it has not yet seen.
func (w *hiveWatch) run(ctx context.Context, events <-chan fsnotify.Event) {
	seen := w.applied
	for {
		current, err := ReadHive(w.dir)
		if err == nil && !reflect.DeepEqual(current, seen) {
			seen = current
			if w.apply(current) {
				return
			}
		}
		if !w.next(ctx, events) {
			return
		}
	}
}

// next waits for an event on the hive file and reports false when the watch
// ends.
func (w *hiveWatch) next(ctx context.Context, events <-chan fsnotify.Event) bool {
	for {
		select {
		case <-ctx.Done():
			return false
		case event, ok := <-events:
			if !ok {
				return false
			}
			if filepath.Base(event.Name) == hiveFile {
				return true
			}
		}
	}
}

// apply reports whether current asks the bee to restart, and tells the
// renamed hook about a change that needs none.
func (w *hiveWatch) apply(current *Hive) bool {
	if !networkChanged(w.applied, current) {
		if w.renamed != nil && current != nil {
			w.renamed(current)
		}
		return false
	}
	w.mu.Lock()
	w.restart = true
	w.mu.Unlock()
	w.interrupt()
	return true
}

// relaunch replaces the process with the command it was started with.
func relaunch() error {
	executable, err := os.Executable()
	if err != nil {
		return err
	}
	return replaceProcess(executable, os.Args)
}

var errRelaunchUnsupported = errors.New("bee hive: this system cannot restart a bee in place; start it again to use the joined hive")
