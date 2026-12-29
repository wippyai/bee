package term

import (
	"image"
	"image/color"
	"math"
)

// boxArms describes U+2500 to U+257F: the weight of the up, right, down and
// left arm of each, 0 none, 1 light, 2 heavy, 3 double. The diagonals
// U+2571 to U+2573 have no arms.
var boxArms = [128]string{
	"0101", "0202", "1010", "2020", "0101", "0202", "1010", "2020", "0101", "0202", "1010", "2020", "0110", "0210", "0120", "0220",
	"0011", "0012", "0021", "0022", "1100", "1200", "2100", "2200", "1001", "1002", "2001", "2002", "1110", "1210", "2110", "1120",
	"2120", "2210", "1220", "2220", "1011", "1012", "2011", "1021", "2021", "2012", "1022", "2022", "0111", "0112", "0211", "0212",
	"0121", "0122", "0221", "0222", "1101", "1102", "1201", "1202", "2101", "2102", "2201", "2202", "1111", "1112", "1211", "1212",
	"2111", "1121", "2121", "2112", "2211", "1122", "1221", "2212", "1222", "2122", "2221", "2222", "0101", "0202", "1010", "2020",
	"0303", "3030", "0310", "0130", "0330", "0013", "0031", "0033", "1300", "3100", "3300", "1003", "3001", "3003", "1310", "3130",
	"3330", "1013", "3031", "3033", "0313", "0131", "0333", "1303", "3101", "3303", "1313", "3131", "3333", "0110", "0011", "1001",
	"1100", "0000", "0000", "0000", "0001", "1000", "0100", "0010", "0002", "2000", "0200", "0020", "0201", "1020", "0102", "2010",
}

// dashes is the number of dashes of the dashed lines.
func dashes(r rune) int {
	switch {
	case r >= 0x2504 && r <= 0x2507:
		return 3
	case r >= 0x2508 && r <= 0x250b:
		return 4
	case r >= 0x254c && r <= 0x254f:
		return 2
	}
	return 0
}

// drawGeometry draws the box drawing, block element, braille and hexagon runes,
// reaching the edges of the cell where neighbouring cells join.
func drawGeometry(img *image.RGBA, box image.Rectangle, r rune, fg, bg color.RGBA) bool {
	switch {
	case r >= 0x256d && r <= 0x2570:
		drawArc(img, box, r, fg)
	case r >= 0x2571 && r <= 0x2573:
		drawDiagonal(img, box, r, fg)
	case r >= 0x2500 && r <= 0x257f:
		drawArms(img, box, boxArms[r-0x2500], dashes(r), fg)
	case r >= 0x2580 && r <= 0x259f:
		drawBlock(img, box, r, fg, bg)
	case r >= 0x2800 && r <= 0x28ff:
		drawBraille(img, box, r, fg)
	case r == 0x2b21:
		drawHexagon(img, box, fg)
	default:
		return false
	}
	return true
}

// drawHexagon draws the outline of a hexagon with its points up and down.
func drawHexagon(img *image.RGBA, box image.Rectangle, fg color.RGBA) {
	cx, cy := box.Min.X+cellW/2, box.Min.Y+cellH/2
	half, high := cellW/2, cellW/2
	corners := []image.Point{{cx, cy - high}, {cx + half, cy - high/2}, {cx + half, cy + high/2}, {cx, cy + high}, {cx - half, cy + high/2}, {cx - half, cy - high/2}}
	for i, from := range corners {
		drawLine(img, from, corners[(i+1)%len(corners)], fg)
	}
}

func drawLine(img *image.RGBA, from, to image.Point, fg color.RGBA) {
	delta := to.Sub(from)
	steps := max(abs(delta.X), abs(delta.Y), 1)
	for i := 0; i <= steps; i++ {
		img.SetRGBA(from.X+int(math.Round(float64(delta.X*i)/float64(steps))), from.Y+int(math.Round(float64(delta.Y*i)/float64(steps))), fg)
	}
}

func drawArms(img *image.RGBA, box image.Rectangle, arms string, dash int, fg color.RGBA) {
	cx, cy := box.Min.X+cellW/2, box.Min.Y+cellH/2
	for i, direction := range []image.Point{{0, -1}, {1, 0}, {0, 1}, {-1, 0}} {
		weight := int(arms[i] - '0')
		if weight == 0 {
			continue
		}
		offsets, thick, past := []int{0}, 1, 0
		switch weight {
		case 2:
			thick = 3
			past = 1
		case 3:
			offsets, past = []int{-2, 2}, 2
		}
		for _, off := range offsets {
			var line image.Rectangle
			lo := off - thick/2
			switch {
			case direction.Y < 0:
				line = image.Rect(cx+lo, box.Min.Y, cx+lo+thick, cy+past+1)
			case direction.Y > 0:
				line = image.Rect(cx+lo, cy-past, cx+lo+thick, box.Max.Y)
			case direction.X > 0:
				line = image.Rect(cx-past, cy+lo, box.Max.X, cy+lo+thick)
			default:
				line = image.Rect(box.Min.X, cy+lo, cx+past+1, cy+lo+thick)
			}
			if dash == 0 {
				fill(img, line, fg)
				continue
			}
			for y := line.Min.Y; y < line.Max.Y; y++ {
				for x := line.Min.X; x < line.Max.X; x++ {
					along, length := x-box.Min.X, cellW
					if direction.Y != 0 {
						along, length = y-box.Min.Y, cellH
					}
					if (along*dash*2/length)%2 == 0 {
						img.SetRGBA(x, y, fg)
					}
				}
			}
		}
	}
}

// drawArc draws a rounded corner: a quarter circle of half the cell width
// joined by straight ends to the edges.
func drawArc(img *image.RGBA, box image.Rectangle, r rune, fg color.RGBA) {
	cx, cy := box.Min.X+cellW/2, box.Min.Y+cellH/2
	radius := cellW / 2
	sx, sy := 1, 1
	switch r {
	case 0x256e:
		sx = -1
	case 0x256f:
		sx, sy = -1, -1
	case 0x2570:
		sy = -1
	}
	ox, oy := cx+sx*radius, cy+sy*radius
	for step := 0; step <= 64; step++ {
		a := float64(step) / 64 * math.Pi / 2
		x := ox - sx*int(math.Round(math.Cos(a)*float64(radius)))
		y := oy - sy*int(math.Round(math.Sin(a)*float64(radius)))
		img.SetRGBA(x, y, fg)
	}
	if sx > 0 {
		fill(img, image.Rect(ox, cy, box.Max.X, cy+1), fg)
	} else {
		fill(img, image.Rect(box.Min.X, cy, ox+1, cy+1), fg)
	}
	if sy > 0 {
		fill(img, image.Rect(cx, oy, cx+1, box.Max.Y), fg)
	} else {
		fill(img, image.Rect(cx, box.Min.Y, cx+1, oy+1), fg)
	}
}

func drawDiagonal(img *image.RGBA, box image.Rectangle, r rune, fg color.RGBA) {
	for y := 0; y < cellH; y++ {
		x := y * (cellW - 1) / (cellH - 1)
		if r != 0x2572 {
			img.SetRGBA(box.Min.X+cellW-1-x, box.Min.Y+y, fg)
		}
		if r != 0x2571 {
			img.SetRGBA(box.Min.X+x, box.Min.Y+y, fg)
		}
	}
}

func drawBlock(img *image.RGBA, box image.Rectangle, r rune, fg, bg color.RGBA) {
	// part is a rectangle in eighths of the cell.
	part := func(x0, y0, x1, y1 int) {
		fill(img, image.Rect(box.Min.X+x0*cellW/8, box.Min.Y+y0*cellH/8, box.Min.X+x1*cellW/8, box.Min.Y+y1*cellH/8), fg)
	}
	switch {
	case r == 0x2580:
		part(0, 0, 8, 4)
	case r >= 0x2581 && r <= 0x2588:
		part(0, 8-int(r-0x2580), 8, 8)
	case r >= 0x2589 && r <= 0x258f:
		part(0, 0, 8-int(r-0x2588), 8)
	case r == 0x2590:
		part(4, 0, 8, 8)
	case r >= 0x2591 && r <= 0x2593:
		fill(img, image.Rectangle{Min: box.Min, Max: box.Min.Add(image.Pt(cellW, cellH))}, mix(fg, bg, int(r-0x2590), 4))
	case r == 0x2594:
		part(0, 0, 8, 1)
	case r == 0x2595:
		part(7, 0, 8, 8)
	default:
		// Quadrants as bits: upper left, upper right, lower left, lower right.
		quadrants := [10]int{4, 8, 1, 13, 9, 7, 11, 2, 6, 14}[r-0x2596]
		for bit, at := range []image.Point{{0, 0}, {4, 0}, {0, 4}, {4, 4}} {
			if quadrants&(1<<bit) != 0 {
				part(at.X, at.Y, at.X+4, at.Y+4)
			}
		}
	}
}

func drawBraille(img *image.RGBA, box image.Rectangle, r rune, fg color.RGBA) {
	dots := []image.Point{{0, 0}, {0, 1}, {0, 2}, {1, 0}, {1, 1}, {1, 2}, {0, 3}, {1, 3}}
	for bit, at := range dots {
		if (r-0x2800)&(1<<bit) != 0 {
			x, y := box.Min.X+2+at.X*4, box.Min.Y+2+at.Y*4
			fill(img, image.Rect(x, y, x+2, y+2), fg)
		}
	}
}
