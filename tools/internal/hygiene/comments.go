// SPDX-License-Identifier: MIT

package hygiene

import (
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/wippyai/bee/tools/internal/pytext"
)

// Comment is the text of one comment line and its number in the file.
type Comment struct {
	Line int
	Text string
}

// lexeme reads the token that starts at position i. It returns the end of the
// token, or i when none starts there, and whether the token is a comment.
type lexeme func(text string, i int) (int, bool)

// quoted is the end of a string whose backslash escapes any character, or i
// when the string does not close.
func quoted(text string, i int) int {
	for j := i + 1; j < len(text); j++ {
		switch text[j] {
		case '\\':
			j++
		case text[i]:
			return j + 1
		}
	}
	return i
}

// verbatim is the end of a string without escapes, or i when it does not close.
func verbatim(text string, i int, close string) int {
	if at := strings.Index(text[i+1:], close); at >= 0 {
		return i + 1 + at + len(close)
	}
	return i
}

func restOfLine(text string, i int) int {
	if at := strings.IndexByte(text[i:], '\n'); at >= 0 {
		return i + at
	}
	return len(text)
}

// longBracket is the end of a Lua long bracket that opens at i, or i.
func longBracket(text string, i int) int {
	if i >= len(text) || text[i] != '[' {
		return i
	}
	j := i + 1
	for j < len(text) && text[j] == '=' {
		j++
	}
	if j >= len(text) || text[j] != '[' {
		return i
	}
	close := "]" + text[i+1:j] + "]"
	if at := strings.Index(text[j+1:], close); at >= 0 {
		return j + 1 + at + len(close)
	}
	return i
}

func luaLexeme(text string, i int) (int, bool) {
	switch text[i] {
	case '-':
		if strings.HasPrefix(text[i:], "--") {
			if end := longBracket(text, i+2); end > i+2 {
				return end, true
			}
			return restOfLine(text, i), true
		}
	case '[':
		return longBracket(text, i), false
	case '"', '\'':
		return quoted(text, i), false
	}
	return i, false
}

func goLexeme(text string, i int) (int, bool) {
	switch text[i] {
	case '/':
		if strings.HasPrefix(text[i:], "//") {
			return restOfLine(text, i), true
		}
		if strings.HasPrefix(text[i:], "/*") {
			if at := strings.Index(text[i+2:], "*/"); at >= 0 {
				return i + 2 + at + 2, true
			}
		}
	case '`':
		return verbatim(text, i, "`"), false
	case '"', '\'':
		return quoted(text, i), false
	}
	return i, false
}

func shellLexeme(text string, i int) (int, bool) {
	switch text[i] {
	case '"':
		return quoted(text, i), false
	case '\'':
		return verbatim(text, i, "'"), false
	case '\\':
		if i+1 < len(text) {
			_, size := utf8.DecodeRuneInString(text[i+1:])
			return i + 1 + size, false
		}
	case '#':
		if before, _ := utf8.DecodeLastRuneInString(text[:i]); i == 0 || before == ';' || pytext.IsSpace(before) {
			return restOfLine(text, i), true
		}
	}
	return i, false
}

type span struct {
	start, end int
	comment    bool
}

func lexemes(text string, lex lexeme) []span {
	var found []span
	for i := 0; i < len(text); {
		end, comment := lex(text, i)
		if end == i {
			i++
			continue
		}
		found = append(found, span{i, end, comment})
		i = end
	}
	return found
}

var heredoc = regexp.MustCompile(`<<(-?)[\s\v\x1c-\x1f\x{85}\pZ]*(?:'([^']+)'|"([^"]+)"|([\pL\pN_]+))`)

type pendingDocument struct {
	delimiter string
	tabs      bool
}

// maskHeredocs preserves line positions while excluding shell here-document data.
func maskHeredocs(text string) string {
	var out strings.Builder
	var pending []pendingDocument
	for _, line := range pytext.Lines(text, true) {
		if len(pending) > 0 {
			body := strings.TrimRight(line, "\r\n")
			if pending[0].tabs {
				body = strings.TrimLeft(body, "\t")
			}
			if body == pending[0].delimiter {
				pending = pending[1:]
			}
			if strings.HasSuffix(line, "\n") {
				out.WriteByte('\n')
			}
			continue
		}
		out.WriteString(line)
		literals := lexemes(line, shellLexeme)
	tokens:
		for _, match := range heredoc.FindAllStringSubmatchIndex(line, -1) {
			for _, s := range literals {
				if s.start <= match[0] && match[0] < s.end {
					continue tokens
				}
			}
			for group := 2; group <= 4; group++ {
				if match[2*group] >= 0 {
					pending = append(pending, pendingDocument{line[match[2*group]:match[2*group+1]], match[3] > match[2]})
					break
				}
			}
		}
	}
	return out.String()
}

// suffix is the extension of the file name; a leading dot starts no extension.
func suffix(path string) string {
	name := path[strings.LastIndexByte(path, '/')+1:]
	if at := strings.LastIndexByte(name, '.'); at > 0 && at < len(name)-1 {
		return name[at:]
	}
	return ""
}

func baseName(path string) string { return path[strings.LastIndexByte(path, '/')+1:] }

var unescapedHash = regexp.MustCompile(`(?:^|[^\\])(#)`)

// comments lists the comment lines of a file, excluding quoted program data.
func comments(path, text string) ([]Comment, error) {
	var found []Comment
	if baseName(path) == "Makefile" {
		for index, line := range pytext.Lines(text, false) {
			if strings.HasPrefix(line, "\t") {
				recipe, err := comments("recipe.sh", line)
				if err != nil {
					return nil, err
				}
				for _, c := range recipe {
					found = append(found, Comment{index + 1, c.Text})
				}
			} else if marker := unescapedHash.FindStringSubmatchIndex(line); marker != nil {
				found = append(found, Comment{index + 1, line[marker[2]:]})
			}
		}
		return found, nil
	}
	var lex lexeme
	switch suffix(path) {
	case ".py":
		return pythonComments(text), nil
	case ".yml", ".yaml":
		return yamlComments(text)
	case ".lua":
		lex = luaLexeme
	case ".go":
		lex = goLexeme
	default:
		lex = shellLexeme
		text = maskHeredocs(text)
	}
	line, position := 1, 0
	for _, token := range lexemes(text, lex) {
		line += strings.Count(text[position:token.start], "\n")
		position = token.start
		if !token.comment {
			continue
		}
		for offset, part := range pytext.Lines(text[token.start:token.end], false) {
			found = append(found, Comment{line + offset, pytext.Strip(part)})
		}
	}
	return found, nil
}
