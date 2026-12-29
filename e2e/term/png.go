package term

import (
	_ "embed"
	"image"
	"image/color"
	"image/draw"
	"slices"
	"strconv"
	"sync"

	"github.com/wippyai/tty/text"
	"github.com/wippyai/tty/vt/screen"
	"golang.org/x/image/font"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/font/sfnt"
	"golang.org/x/image/math/fixed"
)

// DejaVu Sans Mono, under the Bitstream Vera licence in font/LICENSE.
var (
	//go:embed font/DejaVuSansMono.ttf
	regularTTF []byte
	//go:embed font/DejaVuSansMono-Bold.ttf
	boldTTF []byte
)

const (
	cellW    = 9
	cellH    = 18
	baseline = 14
	fontSize = 15
)

var (
	defaultFg = color.RGBA{0xd8, 0xdb, 0xe0, 0xff}
	defaultBg = color.RGBA{0x10, 0x12, 0x16, 0xff}
	rulerFg   = color.RGBA{0x8a, 0x91, 0x9c, 0xff}
	gridLine  = color.RGBA{0xff, 0x40, 0xa0, 0xff}
	markColor = color.RGBA{0xff, 0xd0, 0x20, 0xff}
)

// Image is a rendered frame.
type Image = image.Image

// RenderOptions change what a PNG shows.
type RenderOptions struct {
	// Grid adds a ruler of cell coordinates and a line every ten cells.
	// Origin is the cell position of the frame's first cell, for a crop.
	Grid   bool
	Origin Point
	// Outlines frames rectangles of cells and names those that have a name.
	Outlines []Outline
}

// Outline is a rectangle of cells outlined on a PNG.
type Outline struct {
	Rect Rect
	Name string
}

type typeface struct {
	font *sfnt.Font
	face font.Face
}

var faces = sync.OnceValue(func() [2]typeface {
	var out [2]typeface
	for i, data := range [][]byte{regularTTF, boldTTF} {
		parsed, err := opentype.Parse(data)
		if err != nil {
			panic(err)
		}
		face, err := opentype.NewFace(parsed, &opentype.FaceOptions{Size: fontSize, DPI: 72, Hinting: font.HintingFull})
		if err != nil {
			panic(err)
		}
		out[i] = typeface{font: parsed, face: face}
	}
	return out
})

// renderMu serializes use of the shared font faces, which are not safe for
// concurrent drawing.
var renderMu sync.Mutex

func rgb(c Color, fallback color.RGBA) color.RGBA {
	if c == "" {
		return fallback
	}
	r, g, b, _ := c.Terminal().RGBA()
	return color.RGBA{uint8(r >> 8), uint8(g >> 8), uint8(b >> 8), 0xff}
}

func mix(a, b color.RGBA, part, of int) color.RGBA {
	m := func(x, y uint8) uint8 { return uint8((int(x)*part + int(y)*(of-part)) / of) }
	return color.RGBA{m(a.R, b.R), m(a.G, b.G), m(a.B, b.B), 0xff}
}

func fill(img *image.RGBA, r image.Rectangle, c color.RGBA) {
	draw.Draw(img, r, image.NewUniform(c), image.Point{}, draw.Src)
}

func colors(cell Cell) (fg, bg color.RGBA) {
	fg, bg = rgb(cell.Fg, defaultFg), rgb(cell.Bg, defaultBg)
	if cell.Attrs&text.AttrReverse != 0 {
		fg, bg = bg, fg
	}
	if cell.Attrs&text.AttrFaint != 0 {
		fg = mix(fg, bg, 3, 5)
	}
	if cell.Attrs&text.AttrConceal != 0 {
		fg = bg
	}
	return fg, bg
}

// Render draws the frame at nine by eighteen pixels a cell. It returns the
// runes drawn as a placeholder box because the font has no glyph for them.
func Render(s Snapshot, opts RenderOptions) (Image, []rune) {
	renderMu.Lock()
	defer renderMu.Unlock()
	var offset image.Point
	if opts.Grid {
		offset = image.Pt(5*cellW, cellH)
	}
	img := image.NewRGBA(image.Rect(0, 0, s.Cols*cellW+offset.X, s.Rows*cellH+offset.Y))
	fill(img, img.Bounds(), defaultBg)
	var missing []rune
	for y, row := range s.Cells {
		for x, cell := range row {
			if cell.W == 0 {
				continue
			}
			fg, bg := colors(cell)
			at := offset.Add(image.Pt(x*cellW, y*cellH))
			box := image.Rectangle{Min: at, Max: at.Add(image.Pt(int(cell.W)*cellW, cellH))}
			fill(img, box, bg)
			missing = append(missing, drawCell(img, box, cell, fg, bg)...)
		}
	}
	drawCursor(img, offset, s)
	drawOutlines(img, offset, opts)
	if opts.Grid {
		drawGrid(img, offset, s, opts.Origin)
	}
	slices.Sort(missing)
	return img, slices.Compact(missing)
}

// drawOutlines draws each outline and its name in a tag on its top edge.
func drawOutlines(img *image.RGBA, offset image.Point, opts RenderOptions) {
	face := faces()[1].face
	for _, mark := range opts.Outlines {
		at := offset.Add(image.Pt((mark.Rect.X-opts.Origin.X)*cellW, (mark.Rect.Y-opts.Origin.Y)*cellH))
		box := image.Rectangle{Min: at, Max: at.Add(image.Pt(mark.Rect.W*cellW, mark.Rect.H*cellH))}
		outline(img, box, markColor)
		outline(img, box.Inset(1), markColor)
		if mark.Name == "" {
			continue
		}
		d := font.Drawer{Src: image.NewUniform(defaultBg), Face: face}
		tag := image.Rectangle{Min: at, Max: at.Add(image.Pt(d.MeasureString(mark.Name).Ceil()+6, cellH))}
		fill(img, tag, markColor)
		d.Dst, d.Dot = img, fixed.P(tag.Min.X+3, tag.Min.Y+baseline)
		d.DrawString(mark.Name)
	}
}

func drawCell(img *image.RGBA, box image.Rectangle, cell Cell, fg, bg color.RGBA) []rune {
	var missing []rune
	clip := img.SubImage(box).(*image.RGBA)
	face := faces()[0]
	if cell.Attrs&text.AttrBold != 0 {
		face = faces()[1]
	}
	var buf sfnt.Buffer
	for i, r := range cell.Glyph() {
		switch {
		case r == ' ':
		case drawGeometry(clip, box, r, fg, bg):
		default:
			if index, err := face.font.GlyphIndex(&buf, r); err != nil || index == 0 {
				// Combining marks and joiners of a cluster that the font lacks
				// leave the base glyph as it is.
				if i == 0 {
					placeholder(clip, box, fg)
				}
				missing = append(missing, r)
				continue
			}
			d := font.Drawer{Dst: clip, Src: image.NewUniform(fg), Face: face.face,
				Dot: fixed.P(box.Min.X, box.Min.Y+baseline)}
			d.DrawString(string(r))
		}
	}
	if cell.Underline != text.UnderlineNone {
		color := fg
		if cell.UnderlineColor != "" {
			color = rgb(cell.UnderlineColor, fg)
		}
		fill(img, image.Rect(box.Min.X, box.Min.Y+baseline+2, box.Max.X, box.Min.Y+baseline+3), color)
		if cell.Underline == text.UnderlineDouble {
			fill(img, image.Rect(box.Min.X, box.Min.Y+baseline, box.Max.X, box.Min.Y+baseline+1), color)
		}
	}
	if cell.Attrs&text.AttrStrikethrough != 0 {
		fill(img, image.Rect(box.Min.X, box.Min.Y+cellH/2, box.Max.X, box.Min.Y+cellH/2+1), fg)
	}
	return missing
}

func placeholder(img *image.RGBA, box image.Rectangle, c color.RGBA) {
	outline(img, box.Inset(1), c)
}

func outline(img *image.RGBA, r image.Rectangle, c color.RGBA) {
	fill(img, image.Rect(r.Min.X, r.Min.Y, r.Max.X, r.Min.Y+1), c)
	fill(img, image.Rect(r.Min.X, r.Max.Y-1, r.Max.X, r.Max.Y), c)
	fill(img, image.Rect(r.Min.X, r.Min.Y, r.Min.X+1, r.Max.Y), c)
	fill(img, image.Rect(r.Max.X-1, r.Min.Y, r.Max.X, r.Max.Y), c)
}

func drawCursor(img *image.RGBA, offset image.Point, s Snapshot) {
	if !s.Cursor.Visible || s.Cursor.Y >= len(s.Cells) || s.Cursor.X >= s.Cols {
		return
	}
	at := offset.Add(image.Pt(s.Cursor.X*cellW, s.Cursor.Y*cellH))
	box := image.Rectangle{Min: at, Max: at.Add(image.Pt(cellW, cellH))}
	switch s.Cursor.Shape {
	case screen.CursorUnderline:
		fill(img, image.Rect(box.Min.X, box.Max.Y-2, box.Max.X, box.Max.Y), defaultFg)
	case screen.CursorBar:
		fill(img, image.Rect(box.Min.X, box.Min.Y, box.Min.X+2, box.Max.Y), defaultFg)
	default:
		outline(img, box, defaultFg)
		outline(img, box.Inset(1), defaultFg)
	}
}

func drawGrid(img *image.RGBA, offset image.Point, s Snapshot, origin Point) {
	face := faces()[0].face
	label := func(x, y, n int) {
		d := font.Drawer{Dst: img, Src: image.NewUniform(rulerFg), Face: face, Dot: fixed.P(x, y+baseline)}
		d.DrawString(strconv.Itoa(n))
	}
	for x := 0; x < s.Cols; x++ {
		if (origin.X+x)%10 == 0 {
			px := offset.X + x*cellW
			label(px, 0, origin.X+x)
			for py := offset.Y; py < img.Bounds().Max.Y; py += 3 {
				img.SetRGBA(px, py, gridLine)
			}
		}
	}
	for y := 0; y < s.Rows; y++ {
		if (origin.Y+y)%5 == 0 {
			py := offset.Y + y*cellH
			label(0, py, origin.Y+y)
			for px := offset.X; px < img.Bounds().Max.X; px += 3 {
				img.SetRGBA(px, py, gridLine)
			}
		}
	}
}
