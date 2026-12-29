package term

import (
	"fmt"
	"strconv"
	"strings"

	"github.com/wippyai/tty/text"
	"github.com/wippyai/tty/vt"
	"github.com/wippyai/tty/vt/screen"
)

// SnapshotVersion is the version of the JSON form of a Snapshot.
const SnapshotVersion = 1

// Color is a cell color: "" for the terminal default, "iN" for palette entry
// N, "#rrggbb" for a 24-bit color.
type Color string

func colorOf(c text.Color) Color {
	switch c.Kind() {
	case text.ColorNone:
		return ""
	case text.ColorRGB:
		r, g, b, _ := c.RGBA()
		return Color(fmt.Sprintf("#%02x%02x%02x", r>>8, g>>8, b>>8))
	}
	return Color("i" + strconv.Itoa(int(c.Index())))
}

// Terminal returns the emulator form of the color.
func (c Color) Terminal() text.Color {
	switch {
	case strings.HasPrefix(string(c), "#"):
		v, _ := text.ParseColor(string(c))
		return v
	case strings.HasPrefix(string(c), "i"):
		n, err := strconv.Atoi(string(c[1:]))
		if err != nil || n < 0 || n > 255 {
			return text.Color{}
		}
		if n < 16 {
			return text.Basic(uint8(n))
		}
		return text.Indexed(uint8(n))
	}
	return text.Color{}
}

// Cell is one grid position. A wide grapheme occupies a cell of width 2
// followed by a continuation cell of width 0.
type Cell struct {
	G              string         `json:"g,omitempty"`
	W              uint8          `json:"w"`
	Fg             Color          `json:"fg,omitempty"`
	Bg             Color          `json:"bg,omitempty"`
	Attrs          text.Attr      `json:"attrs,omitempty"`
	Underline      text.Underline `json:"underline,omitempty"`
	UnderlineColor Color          `json:"underline_color,omitempty"`
}

// Style returns the SGR state of the cell.
func (c Cell) Style() text.Style {
	return text.Style{Fg: c.Fg.Terminal(), Bg: c.Bg.Terminal(), UnderlineColor: c.UnderlineColor.Terminal(),
		Underline: c.Underline, Attrs: c.Attrs}
}

// Glyph is the text the cell shows: a space when it is blank and nothing for
// the second half of a wide grapheme.
func (c Cell) Glyph() string {
	switch {
	case c.W == 0:
		return ""
	case c.G == "":
		return " "
	}
	return c.G
}

// Cursor is the cursor position (zero based) and appearance.
type Cursor struct {
	X       int                `json:"x"`
	Y       int                `json:"y"`
	Visible bool               `json:"visible"`
	Shape   screen.CursorShape `json:"shape"`
}

// Snapshot is the canonical form of one observable frame.
type Snapshot struct {
	Version    int      `json:"version"`
	Generation uint64   `json:"generation"`
	Cols       int      `json:"cols"`
	Rows       int      `json:"rows"`
	Cursor     Cursor   `json:"cursor"`
	Alternate  bool     `json:"alternate"`
	Modes      vt.Modes `json:"modes"`
	Title      string   `json:"title,omitempty"`
	// Torn marks a frame taken because a synchronized update did not end
	// within its bound.
	Torn  bool     `json:"torn,omitempty"`
	Cells [][]Cell `json:"cells"`
}

func capture(emu *vt.Terminal) Snapshot {
	scr := emu.Screen()
	cols, rows := scr.Size()
	cursor := scr.Cursor()
	snap := Snapshot{Version: SnapshotVersion, Cols: cols, Rows: rows, Alternate: scr.Alternate(), Modes: emu.Modes(), Title: emu.Title(),
		Cursor: Cursor{X: min(max(cursor.X, 0), cols-1), Y: min(max(cursor.Y, 0), rows-1), Visible: cursor.Visible, Shape: cursor.Shape},
		Cells:  make([][]Cell, rows)}
	for y := range snap.Cells {
		line := scr.Line(y)
		out := make([]Cell, cols)
		wide := false
		for x := range out {
			var src screen.Cell
			if x < len(line) {
				src = line[x]
			}
			cell := Cell{G: src.Cluster, W: 1, Fg: colorOf(src.Style.Fg), Bg: colorOf(src.Style.Bg),
				Attrs: src.Style.Attrs, Underline: src.Style.Underline, UnderlineColor: colorOf(src.Style.UnderlineColor)}
			switch {
			case wide:
				cell.W, cell.G = 0, ""
			case src.Wide:
				cell.W = 2
			}
			wide = cell.W == 2
			out[x] = cell
		}
		snap.Cells[y] = out
	}
	return snap
}

// Row returns the text of row y without trailing blanks.
func (s Snapshot) Row(y int) string {
	if y < 0 || y >= len(s.Cells) {
		return ""
	}
	var b strings.Builder
	for _, cell := range s.Cells[y] {
		b.WriteString(cell.Glyph())
	}
	return strings.TrimRight(b.String(), " ")
}

// Text returns the screen as one line per row.
func (s Snapshot) Text() string {
	lines := make([]string, len(s.Cells))
	for y := range lines {
		lines[y] = s.Row(y)
	}
	return strings.Join(lines, "\n")
}

// Point is a zero-based cell position.
type Point struct{ X, Y int }

// Rect is a zero-based cell rectangle.
type Rect struct{ X, Y, W, H int }

// Contains reports whether p lies in r.
func (r Rect) Contains(p Point) bool {
	return p.X >= r.X && p.X < r.X+r.W && p.Y >= r.Y && p.Y < r.Y+r.H
}

// Find returns the first cell of every occurrence of needle within one row.
func (s Snapshot) Find(needle string) []Point {
	var found []Point
	if needle == "" {
		return nil
	}
	for y, row := range s.Cells {
		var b strings.Builder
		var at []int // cell of each byte of the row text
		for x, cell := range row {
			g := cell.Glyph()
			for range len(g) {
				at = append(at, x)
			}
			b.WriteString(g)
		}
		line := b.String()
		for start := 0; ; {
			i := strings.Index(line[start:], needle)
			if i < 0 {
				break
			}
			found = append(found, Point{X: at[start+i], Y: y})
			start += i + len(needle)
		}
	}
	return found
}

// Contains reports whether needle appears within one row.
func (s Snapshot) Contains(needle string) bool { return len(s.Find(needle)) > 0 }

// Crop returns the cells of r, clipped to the screen. The cursor is kept when
// it lies inside.
func (s Snapshot) Crop(r Rect) Snapshot {
	x0, y0 := max(r.X, 0), max(r.Y, 0)
	x1, y1 := min(r.X+r.W, s.Cols), min(r.Y+r.H, s.Rows)
	out := s
	out.Cols, out.Rows = max(x1-x0, 0), max(y1-y0, 0)
	out.Cells = make([][]Cell, 0, out.Rows)
	for y := y0; y < y1; y++ {
		row := append([]Cell(nil), s.Cells[y][x0:x1]...)
		if len(row) > 0 {
			if row[0].W == 0 {
				row[0].W = 1
			}
			if last := len(row) - 1; row[last].W == 2 {
				row[last].W, row[last].G = 1, ""
			}
		}
		out.Cells = append(out.Cells, row)
	}
	out.Cursor.X, out.Cursor.Y = s.Cursor.X-x0, s.Cursor.Y-y0
	if !(Rect{X: x0, Y: y0, W: out.Cols, H: out.Rows}).Contains(Point{s.Cursor.X, s.Cursor.Y}) {
		out.Cursor.Visible = false
	}
	return out
}
