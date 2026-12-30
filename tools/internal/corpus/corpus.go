// SPDX-License-Identifier: MIT

// Package corpus keeps the docs corpus manifest true to its documents. It
// generates reference drivers, the app capability catalog and the starter app
// from their source definitions, and records every document's byte count and
// SHA-256.
package corpus

import (
	"crypto/sha256"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

//go:embed text
var texts embed.FS

const (
	corpusDirectory = "src/corpus"
	manifestPath    = corpusDirectory + "/manifest.json"
)

var drivers = []struct{ name, title string }{{"opencode", "OpenCode CLI"}}

var order = []string{"env", "descriptor", "profiles", "credentials", "security", "binding"}

var fences = map[string]string{".yaml": "yaml", ".lua": "lua"}

func driverSources(driver string) []string {
	return []string{"drivers/src/" + driver, "src/driver/" + driver}
}

// files lists the files below a directory, none when it does not exist.
func files(root, directory string) ([]string, error) {
	var found []string
	err := filepath.WalkDir(filepath.Join(root, directory), func(path string, entry fs.DirEntry, err error) error {
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
			relative, err := filepath.Rel(root, path)
			if err != nil {
				return err
			}
			found = append(found, filepath.ToSlash(relative))
		}
		return nil
	})
	return found, err
}

func rank(path string) (int, int) {
	parts := strings.Split(path, "/")
	position := slices.Index(order, parts[len(parts)-2])
	if position < 0 {
		position = len(order)
	}
	if parts[len(parts)-1] == "_index.yaml" {
		return position, 0
	}
	return position, 1
}

func driverPage(root, driver, title string) (string, error) {
	var sources []string
	for _, directory := range driverSources(driver) {
		found, err := files(root, directory)
		if err != nil {
			return "", err
		}
		sources = append(sources, found...)
	}
	slices.SortFunc(sources, func(a, b string) int {
		aPosition, aIndex := rank(a)
		bPosition, bIndex := rank(b)
		if c := aPosition - bPosition; c != 0 {
			return c
		}
		if c := aIndex - bIndex; c != 0 {
			return c
		}
		return strings.Compare(a, b)
	})
	parts := []string{
		"# Reference driver: " + title,
		"",
		"The complete " + title + " driver, every file verbatim: the `bee.drivers." + driver + "` entries from the " +
			"bee/drivers module and Bee's own `bee.driver." + driver + "` descriptor, profile and security entries. " +
			"A CLI driver is these entries: the env entries naming its executable, the CLI " +
			"descriptor (version and help probes, login evidence, options), the profiles it admits, " +
			"the credential projections, the security policies, and the binding whose prepare, " +
			"dispatch, normalize, configure and locate functions implement the driver contract " +
			"(`component/driver`).",
		"",
		"To add a driver for a new agent CLI, start from the minimal example in `docs/add_driver`; this page " +
			"shows the full shape a batch-capable CLI with hooks, MCP and a login uses. An overlay driver is named " +
			"`driver.<name>` and defines its entries in `bee.driver.<name>.binding`, `.descriptor`, `.profiles`, " +
			"`.security`, `.types` and `.credentials`. Approving it activates its `harness.driver` binding; it " +
			"declares no activation requirement. Its `.credentials` holds exactly one " +
			"`bee.credential_format` for provider `<name>`: the login file " +
			"under the home and any files to initialize beside it; profiles name the credential `<name>_login`, and " +
			"the descriptor's `provider_home.files` list exactly those files: the login file with kind `login` " +
			"and `source_path` equal to its path, each initialized file with kind `state` and no `source_path`, " +
			"every file with a boolean `optional` and `write_back: false`, since an approved driver's " +
			"machine login is admitted without write-back. " +
			"Approving the driver lets its sessions use the person's machine login for that provider, and no " +
			"other. The executable path is host configuration: leave `env/_index.yaml` out, and in each launch policy replace " +
			"`executable_env` with `executables: {<executable>: <absolute path>}` naming the installed CLI, " +
			"which the person reviews with the overlay.",
		"",
	}
	for _, path := range sources {
		body, err := pytext.ReadText(filepath.Join(root, path))
		if err != nil {
			return "", err
		}
		name := path[strings.LastIndexByte(path, '/')+1:]
		extension := filepath.Ext(name)
		if extension == name {
			extension = ""
		}
		parts = append(parts, "## "+path, "", "```"+fences[extension], strings.TrimRight(body, "\n"), "```", "")
	}
	return strings.Join(parts, "\n"), nil
}

// missing carries an absent or misshapen member of a source document.
type missing struct{ error }

func value(object any, key string) any {
	found, present := asObject(object).Get(key)
	if !present {
		panic(missing{fmt.Errorf("missing member %q", key)})
	}
	return found
}

func as[T any](found any) T {
	typed, ok := found.(T)
	if !ok {
		panic(missing{fmt.Errorf("unexpected value %v", found)})
	}
	return typed
}

func asObject(found any) *pyjson.Object { return as[*pyjson.Object](found) }

func list(object any, key string) []any { return as[[]any](value(object, key)) }

// format writes a scalar as the pages spell it.
func format(found any) string {
	switch v := found.(type) {
	case nil:
		return "None"
	case bool:
		if v {
			return "True"
		}
		return "False"
	case string:
		return v
	case json.Number:
		return v.String()
	case int:
		return strconv.Itoa(v)
	}
	panic(missing{fmt.Errorf("unexpected value %v", found)})
}

func names(items []any) string {
	out := make([]string, len(items))
	for i, item := range items {
		out[i] = as[string](item)
	}
	return strings.Join(out, ", ")
}

func optional(object any, key string) string {
	if _, present := asObject(object).Get(key); !present {
		return "none"
	}
	return orNone(names(list(object, key)))
}

func orNone(text string) string {
	if text == "" {
		return "none"
	}
	return text
}

func embedded(name string) (string, error) {
	data, err := texts.ReadFile("text/" + name)
	return string(data), err
}

func capabilityPage(root string) (page string, err error) {
	defer func() {
		if recovered := recover(); recovered != nil {
			problem, ok := recovered.(missing)
			if !ok {
				panic(recovered)
			}
			err = fmt.Errorf("src/capability/_index.yaml: %w", problem)
		}
	}()
	source, err := os.ReadFile(filepath.Join(root, "src/capability/_index.yaml"))
	if err != nil {
		return "", err
	}
	document, err := yamlload.Load(source)
	if err != nil {
		return "", err
	}
	var catalog any
	for _, entry := range list(document, "entries") {
		if value(entry, "name") == "catalog" {
			catalog = value(entry, "data")
			break
		}
	}
	example, err := embedded("request_example.md")
	if err != nil {
		return "", err
	}
	errorsText, err := embedded("author_errors.json")
	if err != nil {
		return "", err
	}
	authorErrors, err := pyjson.Decode([]byte(errorsText))
	if err != nil {
		return "", err
	}
	parts := []string{"# App capability catalog", "",
		"App permissions: an app asks for host access by listing capabilities on its own application entry. Generated from the host catalog, revision " + format(value(catalog, "revision")) + ". A listed capability requests review; it grants nothing until the person approves it.", "",
		"Use docs search with topic capabilities and a task phrase, or ask `what can an app request to read workspace files`. Read the matching section here for the exact parameters and grants.", "",
		"## Request shape", "",
		"List what the app needs in `meta.application.capabilities` of its `process.lua` entry with `meta.type: bee.application`. Each item is `{capability, parameters, reason}`: `capability` is an exact ID below, `parameters` matches its parameter kinds (omit it for a capability that takes none), and `reason` is one line saying why the app needs it. The host generates the policies and attaches them to the application; do not write targets, paths or policies, and do not author an actor.", "",
		"For example, a database for my app and read access to one workspace folder:", "",
		example, "",
		"## How the person approves", "",
		"Delivering or installing the app files one approval in Needs you. It shows each listed capability in plain words, the catalog text below with your parameters filled in, together with the app's version and pending migrations. Approving installs the generated policies, databases, folders and executors with the app in one step; denying installs nothing. A later version's approval lists what it adds, widens, narrows or removes. Uninstalling removes the grants and keeps the app's databases.", "",
		"Risk class uses the catalog's confirmation class: standard means ordinary approval; explicit means deliberate confirmation for broader effects. Scope and the grant text describe the actual authority.", "",
		"## Errors and fixes", "",
		"Install preflight names the exact field and the value it expects. `<app>` stands for the application entry ID.", ""}
	for _, pair := range as[[]any](authorErrors) {
		entry := as[[]any](pair)
		parts = append(parts, "- "+format(entry[0])+": "+format(entry[1]))
	}
	parts = append(parts, "",
		"## Registry access and installed components", "",
		"No app capability grants registry access. Read installed components through the agent's components tool with operation installed, under its host-selected bee.hub.read policy. hub.manage grants an app Hub reads and changes; there is no read-only app capability. Calling an owner also needs its permitted call path; a capability never admits arbitrary funcs calls.", "")
	for _, capability := range list(catalog, "capabilities") {
		id := format(value(capability, "id"))
		parts = append(parts, "## "+id, "", id+": "+format(value(capability, "text"))+". Risk class: "+
			format(value(capability, "confirm"))+". Template revision: "+format(value(capability, "revision"))+".", "")
		if id == "hub.self_update" {
			parts = append(parts, "Host-only: only the person-operated Library receives this grant; an authored app cannot request Bee self-update.", "")
		}
		usage, err := texts.ReadFile("text/usage." + id + ".md")
		if err == nil {
			parts = append(parts, string(usage), "")
		} else if !errors.Is(err, fs.ErrNotExist) {
			return "", err
		}
		parameters := asObject(value(capability, "parameters"))
		var described []string
		for _, name := range parameters.Keys() {
			described = append(described, name+": "+format(value(parameters, name)))
		}
		parts = append(parts, "Parameters: "+orNone(strings.Join(described, ", "))+".",
			"Runtime modules admitted by this capability: "+optional(capability, "modules")+".",
			"Agent tools for an approved attempt: "+optional(capability, "tools")+".", "",
			"Grants:", "")
		for _, policy := range list(capability, "policies") {
			parts = append(parts, "- "+format(value(policy, "operation"))+" on "+format(value(policy, "resource"))+
				", scope "+pyjson.Dump(value(policy, "scope"), pyjson.Format{SortKeys: true}))
		}
		for _, resource := range list(capability, "resources") {
			parts = append(parts, "- "+format(value(resource, "kind"))+" resource, mode "+format(value(resource, "mode"))+
				", selected by "+format(value(resource, "source")))
		}
		parts = append(parts, "")
	}
	parts = append(parts, "## Unavailable authority", "", "No app capability grants: "+names(list(catalog, "never"))+". Use an isolated app database instead of Bee's core database; let the host select identity and policies; let the person decide approvals; run a view app when the person opens it instead of auto-starting a service.", "")
	return strings.Join(parts, "\n"), nil
}

const starterIntroduction = "# Minimal Bee starter app\n\nCopy this complete JSON array to entries.json in overlay hello. Replace all app.hello prefixes if you rename the overlay. The UI lives in .app, behaviour in .model and tests in .tests. It needs no extra capabilities; an app that needs one lists it on this entry, for example `\"capabilities\": [{\"capability\": \"app.database\", \"parameters\": {\"name\": \"greetings\"}, \"reason\": \"Keep the greetings you save\"}]` inside `meta.application`, and the person approves it at install (docs/app_capabilities). It greets the name it is opened with; it is a singleton, so opening it again while it runs (application_open with new arguments) delivers those arguments to the running window as navigation and it greets the new name. The source is the typed Lua fixture that Bee lints; the greeting tests exercise the same library the app uses. Follow docs/build_bee_app to freeze, preflight, deliver, approve and run the installed tests.\n\n## entries.json\n\n```json\n"

func starterPage(root string) (page string, err error) {
	defer func() {
		if recovered := recover(); recovered != nil {
			problem, ok := recovered.(missing)
			if !ok {
				panic(recovered)
			}
			err = fmt.Errorf("tests/lua/support/starter: %w", problem)
		}
	}()
	found, err := files(root, "tests/lua/support/starter")
	if err != nil {
		return "", err
	}
	indexes := slices.DeleteFunc(found, func(path string) bool { return !strings.HasSuffix(path, "/_index.yaml") })
	slices.SortFunc(indexes, func(a, b string) int { return slices.Compare(strings.Split(a, "/"), strings.Split(b, "/")) })
	entries := []any{}
	for _, index := range indexes {
		source, err := os.ReadFile(filepath.Join(root, index))
		if err != nil {
			return "", err
		}
		document, err := yamlload.Load(source)
		if err != nil {
			return "", fmt.Errorf("%s: %w", index, err)
		}
		for _, row := range list(document, "entries") {
			data := pyjson.O()
			if declared, present := asObject(row).Get("data"); present {
				data = pyjson.Clone(asObject(declared)).(*pyjson.Object)
			}
			for _, field := range []string{"source", "method", "modules", "imports"} {
				held, present := asObject(row).Get(field)
				if !present {
					continue
				}
				if field == "source" {
					file := strings.TrimPrefix(as[string](held), "file://")
					if held, err = pytext.ReadText(filepath.Join(root, filepath.Dir(index), file)); err != nil {
						return "", err
					}
				}
				data.Set(field, held)
			}
			entry := pyjson.O("id", format(value(document, "namespace"))+":"+format(value(row, "name")),
				"kind", value(row, "kind"), "data", data)
			if meta, present := asObject(row).Get("meta"); present {
				entry.Set("meta", meta)
			}
			entries = append(entries, entry)
		}
	}
	encoded := pyjson.Dump(entries, pyjson.Format{Indent: 2, Unicode: true})
	return starterIntroduction + strings.ReplaceAll(encoded, "bee.tests.support.starter.", "app.hello.") + "\n```\n", nil
}

type document struct{ id, title, topic, source, content string }

func generate(root string) ([]document, error) {
	var generated []document
	for _, driver := range drivers {
		page, err := driverPage(root, driver.name, driver.title)
		if err != nil {
			return nil, err
		}
		generated = append(generated, document{"reference_drivers/" + driver.name, "Reference driver: " + driver.title,
			"reference_drivers", strings.Join(driverSources(driver.name), " and "), page})
	}
	capabilities, err := capabilityPage(root)
	if err != nil {
		return nil, err
	}
	starter, err := starterPage(root)
	if err != nil {
		return nil, err
	}
	return append(generated,
		document{"docs/app_capabilities", "App capability catalog", "capabilities", "src/capability/_index.yaml", capabilities},
		document{"reference_apps/starter", "Minimal Bee starter app", "reference_apps", "tests/lua/support/starter", starter}), nil
}

func measure(data []byte) (int, string) { return len(data), fmt.Sprintf("%x", sha256.Sum256(data)) }

// update regenerates the pages and the manifest under root and returns what
// differs from its source. With check it writes nothing.
func update(root string, check bool) (stale []string, err error) {
	defer func() {
		if recovered := recover(); recovered != nil {
			problem, ok := recovered.(missing)
			if !ok {
				panic(recovered)
			}
			err = fmt.Errorf("%s: %w", manifestPath, problem)
		}
	}()
	manifestText, err := pytext.ReadText(filepath.Join(root, manifestPath))
	if err != nil {
		return nil, err
	}
	decoded, err := pyjson.Decode([]byte(manifestText))
	if err != nil {
		return nil, err
	}
	manifest := asObject(decoded)
	documents := list(manifest, "documents")
	index := map[string]int{}
	for i, record := range documents {
		index[format(value(record, "id"))] = i
	}
	generated, err := generate(root)
	if err != nil {
		return nil, err
	}
	for _, page := range generated {
		relative := corpusDirectory + "/" + page.id + ".md"
		target := filepath.Join(root, relative)
		data := []byte(page.content)
		size, digest := measure(data)
		record := pyjson.O("bytes", size, "id", page.id, "sha256", digest,
			"source", "generated: beetool corpus from "+page.source, "title", page.title, "topic", page.topic)
		existing, readError := os.ReadFile(target)
		if readError != nil && !errors.Is(readError, fs.ErrNotExist) {
			return nil, readError
		}
		if readError != nil || string(existing) != page.content {
			stale = append(stale, relative)
			if !check {
				if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
					return nil, err
				}
				if err := os.WriteFile(target, data, 0o644); err != nil {
					return nil, err
				}
			}
		}
		if at, present := index[page.id]; !present {
			stale = append(stale, "manifest record "+page.id)
			index[page.id] = len(documents)
			documents = append(documents, record)
		} else if !pyjson.Equal(documents[at], record) {
			stale = append(stale, "manifest record "+page.id)
			documents[at] = record
		}
	}
	total := 0
	for _, record := range documents {
		id := format(value(record, "id"))
		data, err := os.ReadFile(filepath.Join(root, corpusDirectory, id+".md"))
		if errors.Is(err, fs.ErrNotExist) {
			stale = append(stale, "missing document "+id)
		} else if err != nil {
			return nil, err
		} else {
			size, digest := measure(data)
			held, _ := asObject(record).Get("bytes")
			checksum, _ := asObject(record).Get("sha256")
			if !pyjson.Equal(held, size) || checksum != digest {
				stale = append(stale, "manifest record "+id)
				asObject(record).Set("bytes", size)
				asObject(record).Set("sha256", digest)
			}
		}
		count, err := strconv.Atoi(format(value(record, "bytes")))
		if err != nil {
			return nil, err
		}
		total += count
	}
	manifest.Set("documents", documents)
	manifest.Set("totals", pyjson.O("bytes", total, "documents", len(documents)))
	rendered := pyjson.Dump(manifest, pyjson.Format{Indent: 2, SortKeys: true})
	if strings.HasSuffix(manifestText, "\n") {
		rendered += "\n"
	}
	if rendered != manifestText {
		if !slices.ContainsFunc(stale, func(s string) bool { return strings.HasPrefix(s, "manifest record") }) {
			stale = append(stale, "manifest totals")
		}
		if !check {
			if err := os.WriteFile(filepath.Join(root, manifestPath), []byte(rendered), 0o644); err != nil {
				return nil, err
			}
		}
	}
	return stale, nil
}

func run(root string, check bool, stderr io.Writer) error {
	stale, err := update(root, check)
	if err != nil {
		return err
	}
	if check && len(stale) > 0 {
		fmt.Fprintln(stderr, "docs corpus is stale; run make agent-corpus-local: "+strings.Join(stale, ", "))
		return &cli.Exit{Code: 1}
	}
	return nil
}

// Command updates the corpus of the working directory; --check only reports.
func Command(args []string) error {
	root, err := os.Getwd()
	if err != nil {
		return err
	}
	return run(root, slices.Contains(args, "--check"), os.Stderr)
}
