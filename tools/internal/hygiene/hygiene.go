// SPDX-License-Identifier: MIT

// Package hygiene checks tracked working-tree content; exceptions match one
// path and exact text.
package hygiene

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/wippyai/go-lua/compiler/parse"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
)

const (
	allowlistFile = "build/hygiene_allowlist.json"
	sourceLimit   = 65_536
	fileLimit     = 1_000_000
	// Private host and repository names stay outside the public tree:
	// maintainers supply them through this variable, comma-separated.
	privateTermsEnv = "BEE_HYGIENE_PRIVATE_TERMS"
)

var largeAssets = []string{"assets/bee.gif"}

const space = `[\s\v\x1c-\x1f\x{85}\pZ]`

var editorial = regexp.MustCompile(`(?i)(?:now|previously|no` + space + `+longer|fixed|added|workaround|temporary|` +
	`for` + space + `+now|hack|TODO|FIXME|XXX|legacy)`)

var privateNets = []netip.Prefix{netip.MustParsePrefix("100.64.0.0/10"), netip.MustParsePrefix("10.0.0.0/8"), netip.MustParsePrefix("192.168.0.0/16")}

// wordBounded reports a match of the pattern with no word character on either side.
func wordBounded(pattern *regexp.Regexp, text string) bool {
	for from := 0; from < len(text); {
		match := pattern.FindStringIndex(text[from:])
		if match == nil {
			return false
		}
		start, end := from+match[0], from+match[1]
		before, _ := utf8.DecodeLastRuneInString(text[:start])
		after, _ := utf8.DecodeRuneInString(text[end:])
		if (start == 0 || !pytext.IsWord(before)) && (end == len(text) || !pytext.IsWord(after)) {
			return true
		}
		_, size := utf8.DecodeRuneInString(text[start:])
		from = start + size
	}
	return false
}

func nameByte(c byte) bool {
	return c == '_' || c == '-' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}

// homePath reports a path into a person's home folder: /home/ and a name that
// ends at a slash or a word boundary.
func homePath(text string) bool {
	const prefix = "/home/"
	for from := 0; ; {
		at := strings.Index(text[from:], prefix)
		if at < 0 {
			return false
		}
		start := from + at + len(prefix)
		from += at + 1
		if start >= len(text) || !nameByte(text[start]) {
			continue
		}
		for end := start + 1; end <= len(text); end++ {
			last, _ := utf8.DecodeLastRuneInString(text[:end])
			next, size := utf8.DecodeRuneInString(text[end:])
			if size > 0 && next == '/' || pytext.IsWord(last) != (size > 0 && pytext.IsWord(next)) {
				return true
			}
			if size == 0 || !nameByte(text[end]) && text[end] != '.' {
				break
			}
		}
	}
}

// digits is the end of a run of at most three decimal digits.
func digits(text string, i int) int {
	for count := 0; count < 3; count++ {
		r, size := utf8.DecodeRuneInString(text[i:])
		if !unicode.IsDigit(r) {
			break
		}
		i += size
	}
	return i
}

func dotted(r rune) bool { return r == '.' || pytext.IsWord(r) }

// quad is the end of a dotted quad that starts at i, or i.
func quad(text string, i int) int {
	if before, size := utf8.DecodeLastRuneInString(text[:i]); size > 0 && dotted(before) {
		return i
	}
	end := i
	for group := range 4 {
		next := digits(text, end)
		if next == end {
			return i
		}
		end = next
		if group == 3 {
			break
		}
		if end >= len(text) || text[end] != '.' {
			return i
		}
		end++
	}
	if after, size := utf8.DecodeRuneInString(text[end:]); size > 0 && dotted(after) {
		return i
	}
	return end
}

func privateAddress(text string) bool {
	for i := 0; i < len(text); {
		end := quad(text, i)
		if end == i {
			_, size := utf8.DecodeRuneInString(text[i:])
			i += size
			continue
		}
		if address, err := netip.ParseAddr(text[i:end]); err == nil {
			if slices.ContainsFunc(privateNets, func(network netip.Prefix) bool { return network.Contains(address) }) {
				return true
			}
		}
		i = end
	}
	return false
}

func privateReference(text string) bool {
	for _, term := range strings.Split(os.Getenv(privateTermsEnv), ",") {
		if term = pytext.Strip(term); term != "" && wordBounded(regexp.MustCompile(`(?i)`+regexp.QuoteMeta(term)), text) {
			return true
		}
	}
	return homePath(text) || privateAddress(text)
}

var (
	luaOpen  = regexp.MustCompile(`^--(?:\[=*\[)?`)
	luaClose = regexp.MustCompile(`\]=*\]$`)
)

// luaBody extracts a whole comment line without accepting empty or nested comments.
func luaBody(comment string) string {
	body := pytext.Strip(luaOpen.ReplaceAllString(comment, ""))
	body = pytext.Strip(luaClose.ReplaceAllString(body, ""))
	switch {
	case strings.HasPrefix(body, "--"), body == ";", body == "end", body == "else", body == "do", body == "repeat":
		return ""
	}
	return body
}

// luaParser reports which sources compile, without executing them.
type luaParser func(sources []string) []bool

func parseLua(sources []string) []bool {
	valid := make([]bool, len(sources))
	for i, source := range sources {
		_, err := parse.ParseString(source, "comment")
		valid[i] = err == nil
	}
	return valid
}

// luaStatements parses all candidate comments in one batch and returns those
// that hold Lua statements.
func luaStatements(candidates []string, parser luaParser) map[string]bool {
	var listed, bodies []string
	seen := map[string]bool{}
	for _, comment := range candidates {
		if body := luaBody(comment); body != "" && !seen[comment] {
			seen[comment] = true
			listed, bodies = append(listed, comment), append(bodies, body)
		}
	}
	statements := map[string]bool{}
	if len(bodies) == 0 {
		return statements
	}
	for i, valid := range parser(bodies) {
		if valid {
			statements[listed[i]] = true
		}
	}
	return statements
}

type exception struct{ path, text string }

func loadAllowlist(root string) (map[exception]bool, error) {
	text, err := pytext.ReadText(filepath.Join(root, allowlistFile))
	if err != nil {
		return nil, err
	}
	value, err := pyjson.Decode([]byte(text))
	if err != nil {
		return nil, err
	}
	entries, ok := value.([]any)
	if !ok {
		return nil, errors.New("allowlist must be a list")
	}
	allowed := map[exception]bool{}
	shape := errors.New("each exception needs path, exact text and a one-line reason")
	for _, item := range entries {
		entry, ok := item.(*pyjson.Object)
		if !ok || len(entry.Keys()) != 3 {
			return nil, shape
		}
		var fields [3]string
		for i, name := range []string{"path", "text", "reason"} {
			value, _ := entry.Get(name)
			field, ok := value.(string)
			if !ok || pytext.Strip(field) == "" || strings.ContainsAny(field, "\r\n") {
				return nil, shape
			}
			fields[i] = field
		}
		path := fields[0]
		if strings.HasPrefix(path, "/") || slices.Contains(strings.Split(path, "/"), "..") || strings.ContainsAny(path, "*?[") {
			return nil, errors.New("exception paths must be literal repository-relative paths")
		}
		key := exception{path, fields[1]}
		if allowed[key] {
			return nil, errors.New("duplicate exception: " + path)
		}
		allowed[key] = true
	}
	return allowed, nil
}

func checkFile(path string, data []byte, allowed map[exception]bool, statements map[string]bool) ([]string, error) {
	var findings []string
	report := func(line int, rule, text string) {
		if stripped := pytext.Strip(text); !allowed[exception{path, stripped}] {
			findings = append(findings, fmt.Sprintf("%s:%d: %s: %s", path, line, rule, stripped))
		}
	}
	extension := suffix(path)
	if len(data) > fileLimit && !slices.Contains(largeAssets, path) {
		findings = append(findings, fmt.Sprintf("%s:1: file-size: %d bytes exceeds %d", path, len(data), fileLimit))
	}
	if (extension == ".lua" || extension == ".py" || extension == ".go") && len(data) > sourceLimit {
		findings = append(findings, fmt.Sprintf("%s:1: source-size: %d bytes exceeds %d", path, len(data), sourceLimit))
	}
	text := pytext.Decode(data)
	if privateReference(path) {
		report(1, "private-reference", path)
	}
	serialized := map[string]bool{}
	if path == allowlistFile {
		for key := range allowed {
			serialized[`"text": `+pyjson.Dump(key.text, pyjson.Format{Unicode: true})+","] = true
		}
	}
	for index, line := range pytext.Lines(text, false) {
		if !serialized[pytext.Strip(line)] && privateReference(line) {
			report(index+1, "private-reference", line)
		}
	}
	switch {
	case slices.Contains([]string{".lua", ".py", ".go", ".sh", ".yml", ".yaml"}, extension), baseName(path) == "Makefile":
		found, err := comments(path, text)
		if err != nil {
			return nil, err
		}
		for _, c := range found {
			if wordBounded(editorial, c.Text) {
				report(c.Line, "editorial-comment", c.Text)
			}
			if strings.HasSuffix(path, ".lua") && statements[c.Text] {
				report(c.Line, "commented-code", c.Text)
			}
		}
	}
	return findings, nil
}

func scan(root string, parser luaParser) ([]string, error) {
	allowed, err := loadAllowlist(root)
	if err != nil {
		return nil, err
	}
	listing := exec.Command("git", "ls-files", "-z")
	listing.Dir, listing.Stderr = root, os.Stderr
	out, err := listing.Output()
	if err != nil {
		return nil, fmt.Errorf("git ls-files: %w", err)
	}
	paths := strings.Split(string(out), "\x00")
	var tracked []string
	files := map[string][]byte{}
	var candidates []string
	for _, path := range paths {
		if path == "" {
			continue
		}
		file := filepath.Join(root, path)
		var data []byte
		info, err := os.Lstat(file)
		switch {
		case errors.Is(err, fs.ErrNotExist):
			continue
		case err != nil:
			return nil, err
		case info.Mode()&fs.ModeSymlink != 0:
			target, err := os.Readlink(file)
			if err != nil {
				return nil, err
			}
			data = []byte(target)
		default:
			if data, err = os.ReadFile(file); err != nil {
				return nil, err
			}
		}
		if _, repeated := files[path]; !repeated {
			tracked = append(tracked, path)
		}
		files[path] = data
		if strings.HasSuffix(path, ".lua") {
			found, err := comments(path, pytext.Decode(data))
			if err != nil {
				return nil, err
			}
			for _, c := range found {
				candidates = append(candidates, c.Text)
			}
		}
	}
	statements := luaStatements(candidates, parser)
	var findings []string
	for _, path := range tracked {
		found, err := checkFile(path, files[path], allowed, statements)
		if err != nil {
			return nil, err
		}
		findings = append(findings, found...)
	}
	exceptions := make([]exception, 0, len(allowed))
	for key := range allowed {
		exceptions = append(exceptions, key)
	}
	slices.SortFunc(exceptions, func(a, b exception) int {
		if c := strings.Compare(a.path, b.path); c != 0 {
			return c
		}
		return strings.Compare(a.text, b.text)
	})
	for _, key := range exceptions {
		present, err := holds(root, paths, key)
		if err != nil {
			return nil, err
		}
		if !present {
			findings = append(findings, fmt.Sprintf("%s:1: stale-allowlist: %s: %s", allowlistFile, key.path, key.text))
		}
	}
	return findings, nil
}

// holds reports whether the tracked file still carries the excepted line or comment.
func holds(root string, paths []string, key exception) (bool, error) {
	file := filepath.Join(root, key.path)
	info, err := os.Stat(file)
	if !slices.Contains(paths, key.path) || err != nil || !info.Mode().IsRegular() {
		return false, nil
	}
	text, err := pytext.ReadText(file)
	if err != nil {
		return false, err
	}
	for _, line := range pytext.Lines(text, false) {
		if pytext.Strip(line) == key.text {
			return true, nil
		}
	}
	found, err := comments(key.path, text)
	if err != nil {
		return false, err
	}
	return slices.ContainsFunc(found, func(c Comment) bool { return c.Text == key.text }), nil
}

func report(stdout, stderr io.Writer, scanner func() ([]string, error)) error {
	started := time.Now()
	findings, err := scanner()
	if err != nil {
		fmt.Fprintf(stderr, "%s:1: hygiene-configuration: %v\n", allowlistFile, err)
		return &cli.Exit{Code: 1}
	}
	for _, finding := range findings {
		fmt.Fprintln(stdout, finding)
	}
	fmt.Fprintf(stdout, "Hygiene: %d findings (%.2fs)\n", len(findings), time.Since(started).Seconds())
	if len(findings) > 0 {
		return &cli.Exit{Code: 1}
	}
	return nil
}

// Command checks the repository in the working directory.
func Command([]string) error {
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	return report(os.Stdout, os.Stderr, func() ([]string, error) { return scan(root, parseLua) })
}
