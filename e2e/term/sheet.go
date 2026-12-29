package term

import (
	"image"

	xdraw "golang.org/x/image/draw"
	"golang.org/x/image/font"
	"golang.org/x/image/math/fixed"
)

// Tile is one labelled frame of a contact sheet.
type Tile struct {
	Label string
	Frame Snapshot
}

const (
	sheetGap = 12
	// sheetBound is the widest and tallest a sheet page is, so that a viewer
	// shows its text legibly.
	sheetBound = 3000
)

// ContactSheets lays redacted frames out at their native size under their
// labels, on as many pages as keep each within the bound. A frame wider than a
// page is scaled to it.
func ContactSheets(tiles []Tile) []Image {
	if len(tiles) == 0 {
		return nil
	}
	images := make([]image.Image, len(tiles))
	width, height := 0, 0
	for i, tile := range tiles {
		images[i], _ = Render(tile.Frame.Redacted(), RenderOptions{})
		b := images[i].Bounds()
		w, h := b.Dx(), b.Dy()
		if limit := sheetBound - 2*sheetGap; w > limit {
			w, h = limit, h*limit/w
		}
		width, height = max(width, w), max(height, h)
	}
	columns := max((sheetBound-sheetGap)/(width+sheetGap), 1)
	perColumn := max((sheetBound-sheetGap)/(height+cellH+sheetGap), 1)
	var pages []Image
	for from := 0; from < len(tiles); from += columns * perColumn {
		to := min(from+columns*perColumn, len(tiles))
		pages = append(pages, sheetPage(tiles[from:to], images[from:to], width, height, min(columns, to-from)))
	}
	return pages
}

func sheetPage(tiles []Tile, images []image.Image, width, height, columns int) Image {
	rows := (len(tiles) + columns - 1) / columns
	sheet := image.NewRGBA(image.Rect(0, 0, columns*(width+sheetGap)+sheetGap, rows*(height+cellH+sheetGap)+sheetGap))
	fill(sheet, sheet.Bounds(), rulerFg)
	renderMu.Lock()
	defer renderMu.Unlock()
	for i, tile := range tiles {
		at := image.Pt(sheetGap+(i%columns)*(width+sheetGap), sheetGap+(i/columns)*(height+cellH+sheetGap))
		caption := image.Rect(at.X, at.Y, at.X+width, at.Y+cellH)
		fill(sheet, caption, defaultFg)
		d := font.Drawer{Dst: sheet.SubImage(caption).(*image.RGBA), Src: image.NewUniform(defaultBg),
			Face: faces()[1].face, Dot: fixed.P(at.X+4, at.Y+baseline)}
		d.DrawString(Redact(tile.Label))
		size := images[i].Bounds().Size()
		if size.X > width {
			size = image.Pt(width, size.Y*width/size.X)
		}
		to := at.Add(image.Pt(0, cellH))
		xdraw.CatmullRom.Scale(sheet, image.Rectangle{Min: to, Max: to.Add(size)}, images[i], images[i].Bounds(), xdraw.Src, nil)
	}
	return sheet
}
