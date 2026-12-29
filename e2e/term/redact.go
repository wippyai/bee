package term

import (
	"regexp"
	"strings"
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

// secretSpans returns the byte ranges of s that hold secrets.
func secretSpans(s string) [][2]int {
	var spans [][2]int
	for _, re := range secrets {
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
// cell keeps its width.
func (s Snapshot) Redacted() Snapshot {
	out := s
	out.Title = Redact(s.Title)
	out.Cells = make([][]Cell, len(s.Cells))
	for y, row := range s.Cells {
		row = append([]Cell(nil), row...)
		var b strings.Builder
		var at []int
		for x, cell := range row {
			g := cell.Glyph()
			for range len(g) {
				at = append(at, x)
			}
			b.WriteString(g)
		}
		for _, span := range secretSpans(b.String()) {
			for i := span[0]; i < span[1]; i++ {
				x := at[i]
				if row[x].W == 2 && x+1 < len(row) {
					row[x+1].W, row[x+1].G = 1, "*"
				}
				row[x].W, row[x].G = 1, "*"
			}
		}
		out.Cells[y] = row
	}
	return out
}
