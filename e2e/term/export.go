package term

import (
	"encoding/json"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"unicode"

	"github.com/wippyai/tty/text"
)

// ANSI returns the frame as SGR sequences, text and newlines only, so that
// printing it can run no control function.
func (s Snapshot) ANSI() string {
	var b strings.Builder
	for _, row := range s.Cells {
		var last text.Style
		for _, cell := range row {
			if cell.W == 0 {
				continue
			}
			style := cell.Style()
			b.WriteString(style.Diff(last))
			last = style
			b.WriteString(printable(cell.Glyph()))
		}
		if !last.IsZero() {
			b.WriteString(text.ResetStyle)
		}
		b.WriteByte('\n')
	}
	return b.String()
}

func printable(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return unicode.ReplacementChar
		}
		return r
	}, s)
}

// Files are the exports of one frame.
type Files struct {
	JSON string `json:"json"`
	ANSI string `json:"ansi"`
	Text string `json:"txt"`
	PNG  string `json:"png"`
	// Missing lists runes the PNG renderer has no glyph for.
	Missing string `json:"missing_glyphs,omitempty"`
}

// Write redacts the frame and writes dir/name.{json,ansi,txt,png}.
func Write(dir, name string, s Snapshot, opts RenderOptions) (Files, error) {
	s = s.Redacted()
	base := filepath.Join(dir, name)
	files := Files{JSON: base + ".json", ANSI: base + ".ansi", Text: base + ".txt", PNG: base + ".png"}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return files, err
	}
	raw, err := json.Marshal(s)
	if err != nil {
		return files, err
	}
	image, missing := Render(s, opts)
	files.Missing = string(missing)
	for path, data := range map[string][]byte{files.JSON: raw, files.ANSI: []byte(s.ANSI()), files.Text: []byte(s.Text() + "\n")} {
		if err := os.WriteFile(path, data, 0o644); err != nil {
			return files, err
		}
	}
	return files, WritePNG(files.PNG, image)
}

// Read loads a frame written by Write.
func Read(path string) (Snapshot, error) {
	var s Snapshot
	raw, err := os.ReadFile(path)
	if err != nil {
		return s, err
	}
	return s, json.Unmarshal(raw, &s)
}

// WritePNG writes an image file.
func WritePNG(path string, img Image) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	if err := png.Encode(f, img); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}
