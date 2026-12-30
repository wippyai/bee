// SPDX-License-Identifier: MIT

// Package pytext reads and splits text with the conventions the repository's
// generated files and findings follow: universal newlines, Unicode line
// boundaries and Unicode white space.
package pytext

import (
	"errors"
	"os"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Universal turns CRLF and CR line ends into LF.
func Universal(text string) string {
	return strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
}

// ReadText reads a UTF-8 text file with universal newlines.
func ReadText(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	if !utf8.Valid(data) {
		return "", errors.New(path + " is not UTF-8 text")
	}
	return Universal(string(data)), nil
}

func isBreak(r rune) bool {
	switch r {
	case '\n', '\r', '\v', '\f', 0x1c, 0x1d, 0x1e, 0x85, 0x2028, 0x2029:
		return true
	}
	return false
}

// Lines splits text at every Unicode line boundary, CRLF counting as one. With
// keep the lines retain their ends.
func Lines(text string, keep bool) []string {
	var lines []string
	start := 0
	for i := 0; i < len(text); {
		r, size := utf8.DecodeRuneInString(text[i:])
		if !isBreak(r) {
			i += size
			continue
		}
		end := i + size
		if r == '\r' && end < len(text) && text[end] == '\n' {
			end++
		}
		if keep {
			lines = append(lines, text[start:end])
		} else {
			lines = append(lines, text[start:i])
		}
		start, i = end, end
	}
	if start < len(text) {
		lines = append(lines, text[start:])
	}
	return lines
}

// IsSpace reports Unicode white space, the information separators included.
func IsSpace(r rune) bool { return unicode.IsSpace(r) || (r >= 0x1c && r <= 0x1f) }

// Strip trims white space from both ends.
func Strip(text string) string { return strings.TrimFunc(text, IsSpace) }

// IsWord reports a letter, number or underscore.
func IsWord(r rune) bool { return r == '_' || unicode.IsLetter(r) || unicode.IsNumber(r) }

// Decode reads bytes as UTF-8, replacing each maximal ill-formed subpart with
// one U+FFFD.
func Decode(data []byte) string {
	if utf8.Valid(data) {
		return string(data)
	}
	var out strings.Builder
	for i := 0; i < len(data); {
		r, size := utf8.DecodeRune(data[i:])
		if r != utf8.RuneError || size != 1 {
			out.Write(data[i : i+size])
			i += size
			continue
		}
		out.WriteRune(utf8.RuneError)
		i += subpart(data[i:])
	}
	return out.String()
}

// subpart is the length of the ill-formed sequence that starts data.
func subpart(data []byte) int {
	lead := data[0]
	var need int
	low, high := byte(0x80), byte(0xbf)
	switch {
	case lead >= 0xc2 && lead <= 0xdf:
		need = 1
	case lead >= 0xe0 && lead <= 0xef:
		need = 2
		if lead == 0xe0 {
			low = 0xa0
		}
		if lead == 0xed {
			high = 0x9f
		}
	case lead >= 0xf0 && lead <= 0xf4:
		need = 3
		if lead == 0xf0 {
			low = 0x90
		}
		if lead == 0xf4 {
			high = 0x8f
		}
	default:
		return 1
	}
	n := 1
	for n <= need && n < len(data) && data[n] >= low && data[n] <= high {
		n++
		low, high = 0x80, 0xbf
	}
	return n
}
