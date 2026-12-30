package term

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Change is a cell that differs between two frames.
type Change struct {
	At            Point
	Before, After Cell
}

// cellAt is the cell at (x, y), blank outside the frame.
func (s Snapshot) cellAt(x, y int) Cell {
	if y >= len(s.Cells) || x >= len(s.Cells[y]) {
		return Cell{W: 1}
	}
	return s.Cells[y][x]
}

// Diff lists the cells that differ between before and after, in reading order.
// A cell outside a frame is a blank one.
func Diff(before, after Snapshot) []Change {
	var changes []Change
	for y := range max(before.Rows, after.Rows) {
		for x := range max(before.Cols, after.Cols) {
			b, a := before.cellAt(x, y), after.cellAt(x, y)
			if b.G == " " {
				b.G = ""
			}
			if a.G == " " {
				a.G = ""
			}
			if b != a {
				changes = append(changes, Change{At: Point{X: x, Y: y}, Before: b, After: a})
			}
		}
	}
	return changes
}

// ChangedRects groups changes into rectangles: runs of adjacent cells of a row,
// merged downwards while the next row holds a run of the same columns.
func ChangedRects(changes []Change) []Rect {
	var rects []Rect
	for i := 0; i < len(changes); {
		from := changes[i].At
		j := i + 1
		for j < len(changes) && changes[j].At.Y == from.Y && changes[j].At.X == from.X+(j-i) {
			j++
		}
		run := Rect{X: from.X, Y: from.Y, W: j - i, H: 1}
		i = j
		merged := false
		for k := range rects {
			if r := &rects[k]; r.X == run.X && r.W == run.W && r.Y+r.H == run.Y {
				r.H++
				merged = true
				break
			}
		}
		if !merged {
			rects = append(rects, run)
		}
	}
	return rects
}

// WriteDiff writes dir/name.txt, the changed cells as "x,y before -> after",
// and dir/name.png, the redacted later frame with the changes outlined.
func WriteDiff(dir, name string, before, after Snapshot) (list, png string, err error) {
	before, after = before.Redacted(), after.Redacted()
	changes := Diff(before, after)
	var b strings.Builder
	for _, c := range changes {
		fmt.Fprintf(&b, "%d,%d %q -> %q\n", c.At.X, c.At.Y, c.Before.Glyph(), c.After.Glyph())
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", "", err
	}
	list, png = filepath.Join(dir, name+".txt"), filepath.Join(dir, name+".png")
	if err := os.WriteFile(list, []byte(b.String()), 0o644); err != nil {
		return "", "", err
	}
	var outlines []Outline
	for _, r := range ChangedRects(changes) {
		outlines = append(outlines, Outline{Rect: r})
	}
	image, _ := Render(after, RenderOptions{Outlines: outlines})
	return list, png, WritePNG(png, image)
}
