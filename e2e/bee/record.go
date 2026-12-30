package bee

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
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
	Sheets  []string `json:"sheets,omitempty"`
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
	phase    string
	groups   []string
	tiles    map[string][]term.Tile
	last     time.Time
	// foreign accepts glyphs the renderer lacks, for screens a program other
	// than Bee draws into.
	foreign bool
}

func newRecorder(dir, name, binary string) *Recorder {
	return &Recorder{dir: dir, last: time.Now(), tiles: map[string][]term.Tile{},
		manifest: Manifest{Name: name, Binary: term.Redact(binary), Term: "TERM=xterm-256color COLORTERM=truecolor LANG=C.UTF-8"}}
}

var unsafeName = regexp.MustCompile(`[^a-z0-9]+`)

func slug(s string) string {
	s = strings.Trim(unsafeName.ReplaceAllString(strings.ToLower(s), "-"), "-")
	if len(s) > 48 {
		s = s[:48]
	}
	return s
}

// AllowForeignGlyphs keeps a run with glyphs the renderer lacks from failing,
// for a journey whose windows run a real program. The manifest still lists
// them per frame.
func (r *Recorder) AllowForeignGlyphs() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.foreign = true
}

// fallbacks are the glyphs that recorded frames drew as a box.
func (r *Recorder) fallbacks() error {
	seen := map[rune]string{}
	for _, entry := range r.manifest.Frames {
		for _, glyph := range entry.Files.Missing {
			if _, ok := seen[glyph]; !ok {
				seen[glyph] = entry.Files.PNG
			}
		}
	}
	if len(seen) == 0 || r.foreign {
		return nil
	}
	var list []string
	for _, glyph := range slices.Sorted(maps.Keys(seen)) {
		list = append(list, fmt.Sprintf("%U %q in %s", glyph, glyph, seen[glyph]))
	}
	return fmt.Errorf("frames draw glyphs as boxes, the renderer has no shape for them: %s", strings.Join(list, ", "))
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
	group := slug(strings.TrimSpace(r.phase + " " + entry.Size))
	if _, ok := r.tiles[group]; !ok {
		r.groups = append(r.groups, group)
	}
	r.tiles[group] = append(r.tiles[group], term.Tile{Label: label, Frame: s})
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

// Phase names the part of the journey the following frames belong to. A
// contact sheet holds the frames of one phase at one size.
func (r *Recorder) Phase(name string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.phase = name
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

// Finish writes the contact sheets and the manifest.
func (r *Recorder) Finish() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.manifest.Sheets = nil
	for _, group := range r.groups {
		for i, page := range term.ContactSheets(r.tiles[group]) {
			name := fmt.Sprintf("sheet-%s-%d.png", group, i+1)
			if err := term.WritePNG(filepath.Join(r.dir, name), page); err != nil {
				return err
			}
			r.manifest.Sheets = append(r.manifest.Sheets, name)
		}
	}
	return errors.Join(r.write(), r.fallbacks())
}
