package term

import (
	"regexp"
	"strings"
	"sync"
)

// A secret pattern redacts its first capture group, or the whole match when it
// has none.
var secrets = []*regexp.Regexp{
	regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`),
	regexp.MustCompile(`(?i)\bbearer\s+([A-Za-z0-9._~+/=-]{8,})`),
	regexp.MustCompile(`\b(?:sk|rk)-[A-Za-z0-9_-]{16,}`),
	regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{20,}`),
	regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}(?:\.[A-Za-z0-9_-]+)?`),
	regexp.MustCompile(`\bAIza[A-Za-z0-9_-]{20,}`),
	regexp.MustCompile(`(?i)(?:token|secret|api[_-]?key|password|authorization)["']?\s*[:=]\s*["']?([A-Za-z0-9._~+/-]{8,}=*)`),
}

// hidden are names Hide adds to what is redacted.
var (
	hiddenMu sync.RWMutex
	hidden   []*regexp.Regexp
)

// Hide adds literal texts that are redacted from then on, such as the person's
// home folder. Texts shorter than three bytes are left alone.
func Hide(texts ...string) {
	hiddenMu.Lock()
	defer hiddenMu.Unlock()
	for _, t := range texts {
		if len(t) >= 3 {
			hidden = append(hidden, regexp.MustCompile(regexp.QuoteMeta(t)))
		}
	}
}

// HidePattern adds a pattern redacted from then on.
func HidePattern(pattern string) {
	hiddenMu.Lock()
	defer hiddenMu.Unlock()
	hidden = append(hidden, regexp.MustCompile(pattern))
}

// secretSpans returns the byte ranges of s that hold secrets.
func secretSpans(s string) [][2]int {
	var spans [][2]int
	hiddenMu.RLock()
	all := append(append([]*regexp.Regexp(nil), secrets...), hidden...)
	hiddenMu.RUnlock()
	for _, re := range all {
		for _, m := range re.FindAllStringSubmatchIndex(s, -1) {
			from, to := m[0], m[1]
			if len(m) > 2 && m[2] >= 0 {
				from, to = m[2], m[3]
			}
			spans = append(spans, [2]int{from, to})
		}
	}
	return spans
}

// Redact replaces every secret in s with asterisks, one per rune.
func Redact(s string) string {
	spans := secretSpans(s)
	if len(spans) == 0 {
		return s
	}
	var b strings.Builder
	for i, r := range s {
		hidden := false
		for _, span := range spans {
			hidden = hidden || (i >= span[0] && i < span[1])
		}
		if hidden {
			r = '*'
		}
		b.WriteRune(r)
	}
	return b.String()
}

// Redacted returns a copy of the snapshot whose secrets are asterisks. Every
// cell keeps its width. A secret is found in the logical text of the frame: the
// rows of a pane joined where one row fills its pane and the next continues it.
func (s Snapshot) Redacted() Snapshot {
	out := s
	out.Title = Redact(s.Title)
	out.Cells = make([][]Cell, len(s.Cells))
	for y, row := range s.Cells {
		out.Cells[y] = append([]Cell(nil), row...)
	}
	for _, run := range s.logicalRuns() {
		var b strings.Builder
		var at []Point // cell of each byte of the run's text
		for _, part := range run {
			for x := part.from; x < part.to; x++ {
				g := s.Cells[part.y][x].Glyph()
				for range len(g) {
					at = append(at, Point{X: x, Y: part.y})
				}
				b.WriteString(g)
			}
		}
		for _, span := range secretSpans(b.String()) {
			for i := span[0]; i < span[1]; i++ {
				mask(out.Cells[at[i].Y], at[i].X)
			}
		}
	}
	return out
}

// mask replaces the grapheme at x of row with asterisks of its width.
func mask(row []Cell, x int) {
	if row[x].W == 0 && x > 0 {
		x--
	}
	if row[x].W == 2 && x+1 < len(row) {
		row[x+1].W, row[x+1].G = 1, "*"
	}
	row[x].W, row[x].G = 1, "*"
}

// segment is the text of one row within one pane: the cells [from, to).
type segment struct{ y, from, to int }

// wrapSlack is the blank cells a wrapped row may leave before its pane's edge.
const wrapSlack = 2

// logicalRuns splits every row at the vertical borders of panes into
// segments and chains a segment to the one under it, in the same columns, when
// its text reaches the pane's edge. A segment's blank margins are left out.
func (s Snapshot) logicalRuns() [][]segment {
	type span struct{ left, right int }
	var runs [][]segment
	open := map[span]int{} // pane columns to the run that reaches its edge
	for y, row := range s.Cells {
		next := map[span]int{}
		left := 0
		for x := 0; x <= len(row); x++ {
			if x < len(row) && !isBorder(row[x].G) {
				continue
			}
			from, to := left, x
			for from < to && row[from].Glyph() == " " {
				from++
			}
			for to > from && (row[to-1].Glyph() == " " || row[to-1].Glyph() == "") {
				to--
			}
			pane := span{left, x}
			left = x + 1
			if from == to {
				continue
			}
			part := segment{y: y, from: from, to: to}
			i, continued := open[pane]
			if continued && from-pane.left <= wrapSlack {
				runs[i] = append(runs[i], part)
			} else {
				i = len(runs)
				runs = append(runs, []segment{part})
			}
			if pane.right-to <= wrapSlack {
				next[pane] = i
			}
		}
		open = next
	}
	return runs
}

// isBorder reports a glyph that divides panes: a vertical box-drawing line.
func isBorder(g string) bool { return g == "│" || g == "┃" || g == "║" }
