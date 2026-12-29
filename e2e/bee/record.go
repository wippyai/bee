package bee

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/wippyai/bee/e2e/term"
)

// Entry is one recorded frame in a manifest.
type Entry struct {
	Number     int        `json:"number"`
	Action     string     `json:"action"`
	Size       string     `json:"size"`
	Generation uint64     `json:"generation"`
	Result     string     `json:"result"`
	Failed     bool       `json:"failed,omitempty"`
	ElapsedMS  int64      `json:"elapsed_ms"`
	Files      term.Files `json:"files"`
}

// Manifest describes the artifacts of a run.
type Manifest struct {
	Name   string  `json:"name"`
	Binary string  `json:"binary"`
	Term   string  `json:"term"`
	Frames []Entry `json:"frames"`
	// Timings are reported and asserted nowhere.
	Timings []Timing `json:"timings,omitempty"`
	Sheet   string   `json:"sheet,omitempty"`
}

// Timing is one measured duration.
type Timing struct {
	Name string `json:"name"`
	MS   int64  `json:"ms"`
}

// Recorder numbers the frames of a run and writes the manifest.
type Recorder struct {
	mu       sync.Mutex
	dir      string
	manifest Manifest
	tiles    []term.Tile
	last     time.Time
}

func newRecorder(dir, name, binary string) *Recorder {
	return &Recorder{dir: dir, last: time.Now(),
		manifest: Manifest{Name: name, Binary: binary, Term: "TERM=xterm-256color COLORTERM=truecolor LANG=C.UTF-8"}}
}

var unsafeName = regexp.MustCompile(`[^a-z0-9]+`)

func slug(s string) string {
	s = strings.Trim(unsafeName.ReplaceAllString(strings.ToLower(s), "-"), "-")
	if len(s) > 48 {
		s = s[:48]
	}
	return s
}

// Frame records the frame an action led to and how its assertion ended.
func (r *Recorder) Frame(action string, s term.Snapshot, failure error) (Entry, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	action = term.Redact(action)
	entry := Entry{Number: len(r.manifest.Frames) + 1, Action: action, Size: fmt.Sprintf("%dx%d", s.Cols, s.Rows),
		Generation: s.Generation, Result: "ok", ElapsedMS: time.Since(r.last).Milliseconds()}
	r.last = time.Now()
	if failure != nil {
		entry.Failed, entry.Result = true, term.Redact(failure.Error())
	}
	files, err := term.Write(filepath.Join(r.dir, "frames"), fmt.Sprintf("%03d-%s", entry.Number, slug(action)), s, term.RenderOptions{})
	entry.Files = files
	recorded := entry
	recorded.Files = r.relative(files)
	r.manifest.Frames = append(r.manifest.Frames, recorded)
	label := fmt.Sprintf("%03d %s", entry.Number, action)
	if entry.Failed {
		label = "FAIL " + label
	}
	r.tiles = append(r.tiles, term.Tile{Label: label, Frame: s})
	return entry, errors.Join(err, r.write())
}

// relative names the files from the artifacts directory, so that a manifest
// holds wherever its run is read.
func (r *Recorder) relative(f term.Files) term.Files {
	for _, path := range []*string{&f.JSON, &f.ANSI, &f.Text, &f.PNG} {
		if rel, err := filepath.Rel(r.dir, *path); err == nil {
			*path = rel
		}
	}
	return f
}

// Ring writes the frames that precede a failure.
func (r *Recorder) Ring(name string, frames []term.Snapshot) error {
	var errs []error
	for i, s := range frames {
		_, err := term.Write(filepath.Join(r.dir, "failure", slug(name)), fmt.Sprintf("%02d-gen%d", i+1, s.Generation), s, term.RenderOptions{})
		errs = append(errs, err)
	}
	return errors.Join(errs...)
}

// Timing records a measured duration.
func (r *Recorder) Timing(name string, d time.Duration) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.manifest.Timings = append(r.manifest.Timings, Timing{Name: name, MS: d.Milliseconds()})
}

func (r *Recorder) write() error {
	raw, err := json.MarshalIndent(r.manifest, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(r.dir, "manifest.json"), append(raw, '\n'), 0o644)
}

// Finish writes the contact sheet and the manifest.
func (r *Recorder) Finish() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.tiles) > 0 {
		r.manifest.Sheet = filepath.Join(r.dir, "sheet.png")
		if err := term.WritePNG(r.manifest.Sheet, term.ContactSheet(r.tiles)); err != nil {
			return err
		}
	}
	return r.write()
}
