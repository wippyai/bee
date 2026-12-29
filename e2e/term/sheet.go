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
	sheetColumns = 3
	sheetGap     = 12
)

// ContactSheet lays redacted frames out at half size under their labels.
func ContactSheet(tiles []Tile) Image {
	images := make([]image.Image, len(tiles))
	width, height := 0, 0
	for i, tile := range tiles {
		images[i], _ = Render(tile.Frame.Redacted(), RenderOptions{})
		width = max(width, images[i].Bounds().Dx()/2)
		height = max(height, images[i].Bounds().Dy()/2)
	}
	columns := min(sheetColumns, max(len(tiles), 1))
	rows := (len(tiles) + columns - 1) / columns
	sheet := image.NewRGBA(image.Rect(0, 0, columns*(width+sheetGap)+sheetGap, rows*(height+cellH+sheetGap)+sheetGap))
	fill(sheet, sheet.Bounds(), rulerFg)
	renderMu.Lock()
	defer renderMu.Unlock()
	for i, tile := range tiles {
		at := image.Pt(sheetGap+(i%columns)*(width+sheetGap), sheetGap+(i/columns)*(height+cellH+sheetGap))
		fill(sheet, image.Rect(at.X, at.Y, at.X+width, at.Y+cellH), defaultBg)
		label := sheet.SubImage(image.Rect(at.X, at.Y, at.X+width, at.Y+cellH)).(*image.RGBA)
		d := font.Drawer{Dst: label, Src: image.NewUniform(defaultFg), Face: faces()[1].face, Dot: fixed.P(at.X+4, at.Y+baseline)}
		d.DrawString(Redact(tile.Label))
		half := image.Pt(images[i].Bounds().Dx()/2, images[i].Bounds().Dy()/2)
		to := at.Add(image.Pt(0, cellH))
		xdraw.CatmullRom.Scale(sheet, image.Rectangle{Min: to, Max: to.Add(half)}, images[i], images[i].Bounds(), xdraw.Src, nil)
	}
	return sheet
}
