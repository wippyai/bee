// SPDX-License-Identifier: MIT

package hygiene

import (
	"slices"
	"strings"
)

// pythonString is the end of the string that opens at i, and whether it closes.
// An f-string's expressions hold their own strings.
func pythonString(text string, i int, format bool) (int, bool) {
	quote := text[i : i+1]
	if strings.HasPrefix(text[i:], strings.Repeat(quote, 3)) {
		quote = text[i : i+3]
	}
	depth := 0
	for j := i + len(quote); j < len(text); j++ {
		c := text[j]
		switch {
		case depth > 0 && (c == '"' || c == '\''):
			end, closed := pythonString(text, j, prefixedFormat(text, j))
			if !closed {
				return end, false
			}
			j = end - 1
		case c == '\\':
			j++
		case c == '\n' && len(quote) == 1 && depth == 0:
			return j, false
		case format && c == '{':
			if depth == 0 && j+1 < len(text) && text[j+1] == '{' {
				j++
				continue
			}
			depth++
		case depth > 0 && c == '}':
			depth--
		case depth == 0 && strings.HasPrefix(text[j:], quote):
			return j + len(quote), true
		}
	}
	return len(text), false
}

func prefixedFormat(text string, quote int) bool {
	for i := quote - 1; i >= 0 && i >= quote-2 && strings.IndexByte("rRbBuUfF", text[i]) >= 0; i-- {
		if text[i] == 'f' || text[i] == 'F' {
			return true
		}
	}
	return false
}

// pythonComments lists the # comments of Python source up to the first
// unterminated string or unmatched dedent.
func pythonComments(text string) []Comment {
	var found []Comment
	indents := []int{0}
	line, brackets := 1, 0
	lineStart, continued := true, false
	for i := 0; i < len(text); {
		if lineStart && brackets == 0 && !continued {
			column := 0
		indentation:
			for ; i < len(text); i++ {
				switch text[i] {
				case ' ':
					column++
				case '\t':
					column = (column/8 + 1) * 8
				case '\f':
					column = 0
				default:
					break indentation
				}
			}
			if i < len(text) && !strings.ContainsRune("#\r\n", rune(text[i])) {
				if column > indents[len(indents)-1] {
					indents = append(indents, column)
				} else {
					if !slices.Contains(indents, column) {
						return found
					}
					indents = indents[:slices.Index(indents, column)+1]
				}
			}
			lineStart = false
			continue
		}
		lineStart = false
		switch c := text[i]; c {
		case '\n':
			line++
			lineStart = true
			i++
			continue
		case '#':
			end := restOfLine(text, i)
			found = append(found, Comment{line, strings.TrimRight(text[i:end], "\r")})
			i = end
			continued = false
			continue
		case '\\':
			if rest := text[i+1:]; strings.HasPrefix(rest, "\n") || strings.HasPrefix(rest, "\r\n") {
				i += strings.IndexByte(rest, '\n') + 2
				line++
				continued = true
				continue
			}
		case '"', '\'':
			end, closed := pythonString(text, i, prefixedFormat(text, i))
			if !closed {
				return found
			}
			line += strings.Count(text[i:end], "\n")
			i = end
			continued = false
			continue
		case '(', '[', '{':
			brackets++
		case ')', ']', '}':
			brackets = max(brackets-1, 0)
		}
		if text[i] != ' ' && text[i] != '\t' && text[i] != '\r' {
			continued = false
		}
		i++
	}
	return found
}
