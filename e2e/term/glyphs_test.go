package term

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
)

var luaEscape = regexp.MustCompile(`\\u\{([0-9A-Fa-f]+)\}`)

// Every glyph the product's sources can put on the screen renders in a PNG.
func TestProductGlyphsRender(t *testing.T) {
	seen := map[rune]string{}
	for _, root := range []string{"../../src", "../../drivers/src"} {
		err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
			if err != nil || entry.IsDir() || !(strings.HasSuffix(path, ".lua") || strings.HasSuffix(path, ".yaml")) {
				return err
			}
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			runes := []rune(string(data))
			for _, escape := range luaEscape.FindAllStringSubmatch(string(data), -1) {
				code, err := strconv.ParseUint(escape[1], 16, 32)
				if err != nil {
					return err
				}
				runes = append(runes, rune(code))
			}
			for _, r := range runes {
				if r > 0x7f {
					seen[r] = path
				}
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	if len(seen) == 0 {
		t.Fatal("the product sources hold no glyphs: the scan reads the wrong folders")
	}
	row := make([]Cell, 0, len(seen))
	for r := range seen {
		row = append(row, Cell{G: string(r), W: 1})
	}
	_, missing := Render(Snapshot{Cols: len(row), Rows: 1, Cells: [][]Cell{row}}, RenderOptions{})
	slices.Sort(missing)
	for _, r := range missing {
		t.Errorf("no glyph for %U %q, used in %s", r, r, seen[r])
	}
}
