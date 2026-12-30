// SPDX-License-Identifier: MIT

package hygiene

import (
	"errors"
	"strconv"
	"strings"

	"github.com/wippyai/bee/tools/internal/pytext"
)

// yamlScanner marks the bytes of a YAML stream that belong to scalar tokens.
type yamlScanner struct {
	text   string
	scalar []bool
	at     int
	line   int // offset of the current line
	indent int // column of the innermost block key or entry
	flow   int
}

func (s *yamlScanner) peek(offset int) byte {
	if s.at+offset < len(s.text) {
		return s.text[s.at+offset]
	}
	return 0
}

func blank(c byte) bool     { return c == ' ' || c == '\t' }
func breaking(c byte) bool  { return c == '\n' || c == '\r' || c == 0 }
func separated(c byte) bool { return blank(c) || breaking(c) }
func flowMark(c byte) bool  { return c != 0 && strings.IndexByte(",[]{}", c) >= 0 }

func (s *yamlScanner) mark(start, end int) {
	for i := start; i < end; i++ {
		s.scalar[i] = true
	}
}

func (s *yamlScanner) newline() {
	if s.peek(0) == '\r' && s.peek(1) == '\n' {
		s.at++
	}
	s.at++
	s.line = s.at
}

func (s *yamlScanner) skipLine() {
	for s.at < len(s.text) && !breaking(s.text[s.at]) {
		s.at++
	}
}

func (s *yamlScanner) documentMarker() bool {
	return s.at == s.line && (strings.HasPrefix(s.text[s.at:], "---") || strings.HasPrefix(s.text[s.at:], "...")) &&
		separated(s.peek(3))
}

func (s *yamlScanner) quotedScalar() error {
	start, quote := s.at, s.text[s.at]
	for s.at++; s.at < len(s.text); s.at++ {
		switch c := s.text[s.at]; {
		case c == '\\' && quote == '"':
			if s.at+1 < len(s.text) && !breaking(s.text[s.at+1]) {
				s.at++
			}
		case c == quote:
			if quote == '\'' && s.peek(1) == '\'' {
				s.at++
				continue
			}
			s.at++
			s.mark(start, s.at)
			return nil
		case c == '\n':
			s.line = s.at + 1
			if s.at+1 < len(s.text) {
				s.at++
				marker := s.documentMarker()
				s.at--
				if marker {
					return errors.New("found unexpected document indicator while scanning a quoted scalar")
				}
			}
		}
	}
	return errors.New("found unexpected end of stream while scanning a quoted scalar")
}

func (s *yamlScanner) blockScalar() {
	start := s.at
	explicit := 0
	for s.at++; s.at < len(s.text) && strings.IndexByte("+-0123456789", s.text[s.at]) >= 0; s.at++ {
		if digit, err := strconv.Atoi(s.text[s.at : s.at+1]); err == nil {
			explicit = digit
		}
	}
	s.skipLine()
	width := 0
	if explicit > 0 {
		width = max(s.indent, 0) + explicit
	}
	end := s.at
	for s.at < len(s.text) {
		s.newline()
		column := 0
		for s.peek(0) == ' ' && (width == 0 || column < width) {
			s.at++
			column++
		}
		if breaking(s.peek(0)) && s.at < len(s.text) {
			end = s.at
			continue
		}
		if width == 0 {
			width = max(column, s.indent+1)
		}
		if column < width || s.at >= len(s.text) {
			break
		}
		s.skipLine()
		end = s.at
	}
	s.mark(start, end)
	s.at = end
}

// plainEnd is where the plain scalar content of the current line stops.
func (s *yamlScanner) plainEnd() {
	for ; s.at < len(s.text) && !breaking(s.text[s.at]); s.at++ {
		c := s.text[s.at]
		if c == '#' && blank(s.text[s.at-1]) {
			return
		}
		if c == ':' && (separated(s.peek(1)) || s.flow > 0 && flowMark(s.peek(1))) {
			return
		}
		if s.flow > 0 && flowMark(c) {
			return
		}
	}
}

func (s *yamlScanner) plainScalar() {
	start := s.at
	s.plainEnd()
	end := s.at
	for s.at < len(s.text) && breaking(s.text[s.at]) {
		at, line := s.at, s.line
		for s.at < len(s.text) && separated(s.text[s.at]) {
			if breaking(s.text[s.at]) {
				s.newline()
			} else {
				s.at++
			}
		}
		if s.at >= len(s.text) || s.text[s.at] == '#' || s.documentMarker() ||
			s.flow == 0 && s.at-s.line < s.indent+1 {
			s.at, s.line = at, line
			break
		}
		from := s.at
		s.plainEnd()
		if s.at == from {
			s.at, s.line = at, line
			break
		}
		end = s.at
	}
	for end > start && separated(s.text[end-1]) {
		end--
	}
	s.mark(start, end)
}

func (s *yamlScanner) scan() error {
	keyColumn, valued := -1, false
	for s.at < len(s.text) {
		c := s.text[s.at]
		switch {
		case breaking(c):
			s.newline()
			keyColumn, valued = -1, false
			continue
		case blank(c):
			if c == '\t' && s.flow == 0 && strings.TrimLeft(s.text[s.line:s.at], " ") == "" {
				rest := strings.TrimLeft(s.text[s.at:], " \t")
				if rest != "" && !breaking(rest[0]) && rest[0] != '#' {
					return errors.New("found a tab character that violates indentation")
				}
			}
			s.at++
			continue
		case c == '#':
			s.skipLine()
			continue
		}
		column := s.at - s.line
		if s.documentMarker() {
			s.indent, s.flow = -1, 0
			s.at += 3
			continue
		}
		switch {
		case c == '%' && column == 0:
			s.skipLine()
		case c == '"' || c == '\'':
			if keyColumn < 0 {
				keyColumn = column
			}
			if err := s.quotedScalar(); err != nil {
				return err
			}
		case (c == '|' || c == '>') && s.flow == 0:
			s.blockScalar()
			keyColumn = -1
		case c == '[' || c == '{':
			s.flow++
			s.at++
		case c == ']' || c == '}':
			s.flow = max(s.flow-1, 0)
			s.at++
		case c == ',':
			s.at++
		case (c == '-' || c == '?') && separated(s.peek(1)):
			if s.flow == 0 {
				s.indent = column
			}
			keyColumn, valued = -1, false
			s.at++
		case c == ':' && (separated(s.peek(1)) || s.flow > 0):
			if s.flow == 0 {
				if valued {
					return errors.New("mapping values are not allowed in this context")
				}
				valued = column > 0 && keyColumn >= 0
				if keyColumn < 0 {
					keyColumn = column
				}
				s.indent = keyColumn
			}
			keyColumn = -1
			s.at++
		case c == '&' || c == '*' || c == '!':
			if keyColumn < 0 {
				keyColumn = column
			}
			for s.at < len(s.text) && !separated(s.text[s.at]) && !(s.flow > 0 && flowMark(s.text[s.at])) {
				s.at++
			}
		case c == '@' || c == '`':
			return errors.New("found character that cannot start any token")
		default:
			if keyColumn < 0 {
				keyColumn = column
			}
			s.plainScalar()
		}
	}
	return nil
}

// yamlComments reports, for each line, the text from its first # outside a scalar.
func yamlComments(text string) ([]Comment, error) {
	s := &yamlScanner{text: text, scalar: make([]bool, len(text)), indent: -1}
	if err := s.scan(); err != nil {
		return nil, errors.New("invalid YAML: " + err.Error())
	}
	var found []Comment
	offset := 0
	for index, line := range pytext.Lines(text, true) {
		for i := range len(line) {
			if line[i] == '#' && !s.scalar[offset+i] {
				found = append(found, Comment{index + 1, pytext.Lines(line[i:], false)[0]})
				break
			}
		}
		offset += len(line)
	}
	return found, nil
}
