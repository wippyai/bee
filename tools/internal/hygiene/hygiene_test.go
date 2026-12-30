package hygiene

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func address(parts ...int) string {
	text := make([]string, len(parts))
	for i, part := range parts {
		text[i] = strconv.Itoa(part)
	}
	return strings.Join(text, ".")
}

func home(user string) string { return strings.Join([]string{"", "home", user, "project"}, "/") }

func allow(pairs ...string) map[exception]bool {
	allowed := map[exception]bool{}
	for i := 0; i+1 < len(pairs); i += 2 {
		allowed[exception{pairs[i], pairs[i+1]}] = true
	}
	return allowed
}

func check(t *testing.T, path, data string, allowed map[exception]bool) []string {
	t.Helper()
	var candidates []string
	if strings.HasSuffix(path, ".lua") {
		found, err := comments(path, data)
		if err != nil {
			t.Fatal(err)
		}
		for _, c := range found {
			candidates = append(candidates, c.Text)
		}
	}
	findings, err := checkFile(path, []byte(data), allowed, luaStatements(candidates, parseLua))
	if err != nil {
		t.Fatal(err)
	}
	return findings
}

// first requires a finding and that its first one carries the text.
func first(t *testing.T, want, path, data string) {
	t.Helper()
	findings := check(t, path, data, nil)
	if len(findings) == 0 || !strings.Contains(findings[0], want) {
		t.Errorf("%s %.80q: want %q in %q", path, data, want, findings)
	}
}

func clean(t *testing.T, path, data string) {
	t.Helper()
	if findings := check(t, path, data, nil); len(findings) != 0 {
		t.Errorf("%s %.80q: %q", path, data, findings)
	}
}

func TestEditorialWordsInEachCommentLanguage(t *testing.T) {
	for _, language := range [][2]string{{"a.lua", "--"}, {"a.py", "#"}, {"a.go", "//"}, {"a.sh", "#"},
		{"a.yml", "#"}, {"a.yaml", "#"}, {"Makefile", "#"}} {
		path, marker := language[0], language[1]
		for _, word := range []string{"now", "previously", "no longer", "fixed", "added", "workaround",
			"temporary", "for now", "hack", "TODO", "FIXME", "XXX", "legacy"} {
			matches := check(t, path, "\n"+marker+" "+word+" behavior\n", nil)
			if len(matches) != 1 || !strings.Contains(matches[0], path+":2: editorial-comment:") {
				t.Errorf("%s %s: %q", path, word, matches)
			}
		}
		clean(t, path, marker+" Validate the input.")
	}
}

func TestCommentMarkersInStringsAreProgramData(t *testing.T) {
	for path, text := range map[string]string{
		"a.lua":    "local s = \"-- TODO\"\nlocal t = [=[-- fixed]=]\n",
		"a.go":     "var s = \"// TODO\"\nvar t = `/* fixed */`\n",
		"a.py":     "s = \"# TODO\"\nt = \"\"\"# fixed\n# hack\"\"\"\n",
		"a.sh":     "echo \"# TODO\"\necho '# fixed'\necho word#hack\n",
		"Makefile": "\techo \"# TODO\"\n",
		"a.yml":    "text: \"# TODO\"\nscript: |\n  # fixed\n",
	} {
		clean(t, path, text)
	}
}

func TestShellHeredocBodyIsDataAndFollowingCommentsAreChecked(t *testing.T) {
	matches := check(t, "a.sh", "cat <<'TEXT'\n# TODO\nTEXT\n# FIXME\n", nil)
	if len(matches) != 1 || !strings.Contains(matches[0], "a.sh:4: editorial-comment:") {
		t.Error(matches)
	}
	first(t, "a.sh:2: editorial-comment:", "a.sh", "echo \"<<EOF\"\n# TODO\n")
	first(t, "editorial-comment", "Makefile", "A := value#TODO")
}

func TestInlineAndMultilineCommentsHaveSourceLines(t *testing.T) {
	for path, text := range map[string]string{
		"a.lua":    "local a = 1 -- TODO\n",
		"a.py":     "a = \"# okay\" # TODO\n",
		"a.go":     "var a = 1 // TODO\n",
		"a.sh":     "echo \"ready\" # TODO\n",
		"a.yml":    "text: \"ready\" # TODO\n",
		"Makefile": "A := value # TODO\n",
	} {
		first(t, ":1: editorial-comment:", path, text)
	}
	first(t, ":2: editorial-comment:", "a.lua", "--[=[\nTODO\n]=]")
	first(t, ":2: editorial-comment:", "a.go", "/*\n * TODO\n */")
}

func TestLuaStatementsCompileWithoutExecution(t *testing.T) {
	for _, statement := range []string{"local value = 3", "value = false", "object.field = 1",
		"return value", "call()", `receiver:run("x")`, "if ready then call() end", "for i=1,3 do call(i) end",
		"function run() return 1 end", `error("must not execute")`} {
		first(t, ":2: commented-code:", "a.lua", "\n-- "+statement)
	}
	for _, prose := range []string{"local state can become available.", "else is stale traffic.",
		"function still executes under a scope.", "terminal:status() observes completion.",
		"meta.sync = RECEIVER. This selects the destination.", "Validate input.", ""} {
		clean(t, "a.lua", "-- "+prose)
	}
	clean(t, "a.lua", "local value = 3\nreturn value")
	clean(t, "a.py", "# call()")
	first(t, "commented-code", "a.lua", "--[[call()]]")
}

func TestPrivateNetworkBoundariesAndDocumentationAddresses(t *testing.T) {
	for _, blocked := range []string{address(100, 64, 0, 0), address(100, 127, 255, 255), address(10, 0, 0, 0),
		address(10, 255, 255, 255), address(192, 168, 0, 0), address(192, 168, 255, 255)} {
		first(t, ":2: private-reference:", "note.md", "\nhttps://"+blocked+":443")
	}
	for _, public := range []string{address(100, 63, 255, 255), address(100, 128, 0, 0), address(11, 0, 0, 1),
		address(192, 167, 255, 255), address(192, 169, 0, 0), address(192, 0, 2, 1),
		address(198, 51, 100, 1), address(203, 0, 113, 1), address(127, 0, 0, 1)} {
		clean(t, "note.md", public)
	}
	clean(t, "note.md", address(10, 0, 0)+"\n999.999.999.999")
}

func TestPersonalPathsNamesRepositoriesAndBinaryContent(t *testing.T) {
	names := []string{"acme-build", "example-private"}
	t.Setenv(privateTermsEnv, strings.Join(names, ","))
	for _, name := range names {
		for _, text := range []string{name, "https://github.com/example/" + name + ".git", strings.ToUpper(name)} {
			first(t, "private-reference", "note.md", text)
		}
	}
	first(t, "private-reference", "note.md", home("user"))
	first(t, "private-reference", "fixture.bin", "\x00"+home("user"))
	first(t, "private-reference", names[0]+"/note.md", "")
	clean(t, "note.md", "/work/project\nhttps://example.org\nacme-buildings")
}

func TestSizeBoundariesAndTheSingleAssetException(t *testing.T) {
	blank := func(size int) string { return strings.Repeat(" ", size) }
	zero := func(size int) string { return strings.Repeat("\x00", size) }
	for _, extension := range []string{"lua", "py", "go"} {
		clean(t, "a."+extension, blank(sourceLimit))
		first(t, "source-size", "a."+extension, blank(sourceLimit+1))
	}
	clean(t, "a.bin", zero(fileLimit))
	first(t, "file-size", "a.bin", zero(fileLimit+1))
	clean(t, "assets/bee.gif", zero(fileLimit+1))
	first(t, "file-size", "other/bee.gif", zero(fileLimit+1))
	if findings := check(t, "a.lua", blank(sourceLimit+1), allow("a.lua", "")); !strings.Contains(findings[0], "source-size") {
		t.Error(findings)
	}
}

func TestAllowlistRequiresExactPathAndText(t *testing.T) {
	for _, text := range []string{"-- fixed transport bound", "-- document()", address(100, 64, 0, 1)} {
		allowed := allow("a.lua", text)
		if findings := check(t, "a.lua", text, allowed); len(findings) != 0 {
			t.Error(text, findings)
		}
		changed := text + " more"
		if text == "-- document()" {
			changed = text + "; other()"
		}
		if len(check(t, "b.lua", text, allowed)) == 0 || len(check(t, "a.lua", changed, allowed)) == 0 {
			t.Error("the exception reaches beyond its path and text:", text)
		}
	}
}

type repository struct {
	t    *testing.T
	root string
}

func newRepository(t *testing.T) repository {
	r := repository{t, t.TempDir()}
	r.write(allowlistFile, "[]")
	return r
}

func (r repository) write(name, content string) {
	r.t.Helper()
	path := filepath.Join(r.root, name)
	os.MkdirAll(filepath.Dir(path), 0o755)
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		r.t.Fatal(err)
	}
}

func (r repository) git(args ...string) {
	r.t.Helper()
	command := exec.Command("git", args...)
	command.Dir = r.root
	if out, err := command.CombinedOutput(); err != nil {
		r.t.Fatalf("%s", out)
	}
}

func (r repository) scan() []string {
	r.t.Helper()
	findings, err := scan(r.root, parseLua)
	if err != nil {
		r.t.Fatal(err)
	}
	return findings
}

func TestTrackedWorkingTreeContentAndStaleExceptions(t *testing.T) {
	r := newRepository(t)
	r.write("tracked.lua", "-- Contract description\n")
	r.write("untracked.lua", "-- TODO\n")
	r.git("init", "-q")
	r.git("add", "build", "tracked.lua")
	expect := func(want string) {
		t.Helper()
		findings := r.scan()
		if want == "" && len(findings) != 0 || want != "" && (len(findings) == 0 || !strings.Contains(findings[0], want)) {
			t.Fatalf("want %q: %q", want, findings)
		}
	}
	expect("")
	r.write("tracked.lua", "-- TODO\n")
	expect("tracked.lua:1:")
	entry := map[string]string{"path": "tracked.lua", "text": "-- TODO", "reason": "Domain fixture."}
	data, _ := json.MarshalIndent([]any{entry}, "", "  ")
	r.write(allowlistFile, string(data)+"\n")
	expect("")
	r.write("tracked.lua", "local value = 1 -- TODO\n")
	expect("")
	r.write("tracked.lua", "-- Description\n")
	expect("stale-allowlist")
	with := func(key, value string) map[string]string {
		changed := map[string]string{"path": "tracked.lua", "text": "-- TODO", "reason": "Domain fixture."}
		changed[key] = value
		return changed
	}
	for _, bad := range []any{map[string]string{"path": "x", "text": "x"}, with("reason", ""), with("path", "*.lua"), 42} {
		data, _ := json.Marshal([]any{bad})
		r.write(allowlistFile, string(data))
		if _, err := loadAllowlist(r.root); err == nil {
			t.Error("accepted", string(data))
		}
	}
}

func TestCommandExitStatusAndDiagnostics(t *testing.T) {
	for _, c := range []struct {
		findings []string
		code     int
	}{{nil, 0}, {[]string{"a.lua:2: commented-code: -- call()"}, 1}} {
		var out bytes.Buffer
		err := report(&out, io.Discard, func() ([]string, error) { return c.findings, nil })
		if code := cli.Status(err, io.Discard); code != c.code || !strings.Contains(out.String(), "Hygiene:") {
			t.Error(code, out.String())
		}
		for _, finding := range c.findings {
			if !strings.Contains(out.String(), finding) {
				t.Error(out.String())
			}
		}
	}
	var diagnostics bytes.Buffer
	err := report(io.Discard, &diagnostics, func() ([]string, error) { return nil, errors.New("broken") })
	if cli.Status(err, io.Discard) != 1 || diagnostics.String() != "build/hygiene_allowlist.json:1: hygiene-configuration: broken\n" {
		t.Error(diagnostics.String())
	}
}

func TestLuaCommentsAcrossFilesUseOneParserBatch(t *testing.T) {
	r := newRepository(t)
	r.write("a.lua", "-- call()\n-- Validate input.\n")
	r.write("b.lua", "-- error(\"must not execute\")\n-- end\n")
	r.git("init", "-q")
	r.git("add", ".")
	var batches [][]string
	findings, err := scan(r.root, func(sources []string) []bool {
		batches = append(batches, sources)
		return parseLua(sources)
	})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"call()", "Validate input.", `error("must not execute")`}
	if len(batches) != 1 || !slices.Equal(batches[0], want) {
		t.Fatalf("%q", batches)
	}
	if len(findings) != 2 || !strings.Contains(findings[0], "commented-code") || !strings.Contains(findings[1], "commented-code") {
		t.Fatal(findings)
	}
}

func TestInvalidYAMLIsAConfigurationError(t *testing.T) {
	for _, text := range []string{"k: \"open\n", "k: a: b\n", "k: @x\n", "a:\n\tb: 1\n"} {
		if _, err := yamlComments(text); err == nil {
			t.Errorf("%q scans", text)
		}
	}
}

func TestLocalAndExistingCILintIncludeHygiene(t *testing.T) {
	for _, target := range []string{"lint", "ci-lint"} {
		command := exec.Command("make", "-n", target)
		command.Dir = "../../.."
		out, err := command.Output()
		if err != nil || !strings.Contains(string(out), "beetool hygiene") {
			t.Fatal(target, err)
		}
	}
}
