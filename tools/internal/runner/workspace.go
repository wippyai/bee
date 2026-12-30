// SPDX-License-Identifier: MIT

package runner

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	"github.com/wippyai/bee/tools/internal/fsutil"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/yamlload"
)

// guardPath is where a shard's workspace holds its process guard; the hygiene
// owner of the suites runs it to inspect the shard's OS processes.
const guardPath = "lua/support/hygiene/process-guard"

func nodeText(node *yamlload.Node, key, fallback string) string {
	if found := yamlload.Get(node, key); found != nil {
		return found.Value
	}
	return fallback
}

func declaredNode(meta *yamlload.Node) limits {
	return limits{nodeText(meta, "timeout", ""), nodeText(meta, "latency", "internal")}
}

// declareDeadlines bounds every test entry by its measured cost, never above its
// declared ceiling, and reports whether the document changes.
func declareDeadlines(document *yamlload.Node, measured costs, suites map[string]int) (bool, error) {
	changed := false
	for _, item := range yamlload.Items(yamlload.Get(document, "entries")) {
		meta := yamlload.Get(item, "meta")
		if yamlload.Text(meta, "type") != "test" {
			continue
		}
		identity := yamlload.Text(item, "name")
		if namespace := yamlload.Get(document, "namespace"); namespace != nil {
			identity = namespace.Value + ":" + identity
		}
		seconds, err := declaredNode(meta).deadline(identity, measured)
		if err != nil {
			return false, err
		}
		deadline := strconv.FormatFloat(seconds, 'g', 6, 64) + "s"
		if yamlload.Text(meta, "timeout") != deadline {
			yamlload.Set(meta, "timeout", deadline)
			changed = true
		}
		if total, shared := suites[nodeText(meta, "suite", "other")]; shared {
			yamlload.Set(meta, "suite_timeout", fmt.Sprintf("%ds", total))
			changed = true
		}
	}
	return changed, nil
}

// wrapSuites runs every test entry through the hygiene wrapper; the entry's own
// function, security and imports move to a body entry.
func wrapSuites(document *yamlload.Node, source string) bool {
	entries := yamlload.Get(document, "entries")
	namespace := yamlload.Text(document, "namespace")
	var bodies []*yamlload.Node
	for _, item := range yamlload.Items(entries) {
		if yamlload.Text(yamlload.Get(item, "meta"), "type") != "test" {
			continue
		}
		body := yamlload.Copy(item)
		name := yamlload.Text(item, "name") + "__body"
		yamlload.Set(body, "name", name)
		yamlload.Set(yamlload.Get(body, "meta"), "type", "test_support")
		yamlload.Set(yamlload.Get(item, "meta"), "hygiene_body", namespace+":"+name)
		yamlload.Set(item, "source", source)
		yamlload.Set(item, "method", "run")
		yamlload.Set(item, "modules", []string{"funcs", "process", "registry", "ctx", "json", "time", "system"})
		yamlload.Set(item, "imports", map[string]string{"bounds": "bee.drivers.values:bounds"})
		yamlload.Delete(item, "security")
		bodies = append(bodies, body)
	}
	for _, body := range bodies {
		yamlload.Append(entries, body)
	}
	return len(bodies) > 0
}

// layout is the repository whose tests a runner copies.
type layout struct{ repo, tests string }

func repositoryLayout(repo string) layout { return layout{repo, filepath.Join(repo, "tests")} }

func (l layout) budgets() string   { return filepath.Join(l.tests, "runner/data/budgets.json") }
func (l layout) durations() string { return filepath.Join(l.tests, "runner/data/durations.json") }

func namedEntry(document *yamlload.Node, name string) (*yamlload.Node, error) {
	for _, item := range yamlload.Items(yamlload.Get(document, "entries")) {
		if yamlload.Text(item, "name") == name {
			return item, nil
		}
	}
	return nil, errors.New("no entry named " + name)
}

// edit rewrites the named entry of an index file.
func edit(path, name string, change func(entry *yamlload.Node)) error {
	document, err := yamlload.File(path)
	if err != nil {
		return err
	}
	found, err := namedEntry(document, name)
	if err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}
	change(found)
	return yamlload.Write(path, document)
}

// copyWorkspace gives a shard its own copy of the composed tests workspace and
// returns the scratch folder that holds its HOME, temporary directory and tools.
func (l layout) copyWorkspace(root, address string, identities []string, measured costs) (string, error) {
	if err := os.Mkdir(root, 0o755); err != nil {
		return "", err
	}
	trees := [][2]string{
		{filepath.Join(l.tests, "lua"), "lua"},
		{filepath.Join(l.tests, "fixtures"), "fixtures"},
		// The drivers module owns its recorded CLI streams; Bee's suites read them too.
		{filepath.Join(l.repo, "drivers/test/fixtures/drivers"), "fixtures/drivers"},
		{filepath.Join(l.tests, ".wippy/composition"), ".wippy/composition"},
		{filepath.Join(l.tests, ".wippy/composition-drivers"), ".wippy/composition-drivers"},
	}
	for _, tree := range trees {
		if err := fsutil.CopyTree(tree[0], filepath.Join(root, tree[1]), fsutil.CopyFile); err != nil {
			return "", err
		}
	}
	for _, name := range []string{"wippy.lock", ".wippy.yaml"} {
		if err := fsutil.CopyFile(filepath.Join(l.tests, name), filepath.Join(root, name)); err != nil {
			return "", err
		}
	}
	if err := os.Symlink(filepath.Join(l.tests, ".wippy/vendor"), filepath.Join(root, ".wippy/vendor")); err != nil {
		return "", err
	}
	if measured == nil {
		recorded, err := readOptional(l.budgets())
		if err != nil {
			return "", err
		}
		if measured, err = samples(recorded); err != nil {
			return "", err
		}
	}
	composition := filepath.Join(root, ".wippy/composition")
	lua := filepath.Join(root, "lua")
	var indexes []string
	for _, tree := range []string{lua, composition, filepath.Join(root, ".wippy/composition-drivers")} {
		found, err := indexFiles(tree)
		if err != nil {
			return "", err
		}
		indexes = append(indexes, found...)
	}
	documents := make([]*pyjson.Object, len(indexes))
	for i, index := range indexes {
		var err error
		if documents[i], err = loadDocument(index); err != nil {
			return "", err
		}
	}
	selected := map[string]bool{}
	for _, identity := range identities {
		selected[identity] = true
	}
	suites, err := suiteLimits(documents, selected, measured)
	if err != nil {
		return "", err
	}
	for _, index := range indexes {
		value, err := os.ReadFile(index)
		if err != nil {
			return "", err
		}
		rewritten := strings.ReplaceAll(string(value), filepath.Join(l.tests, "fixtures"), filepath.Join(root, "fixtures"))
		rewritten = strings.ReplaceAll(rewritten, "state_dir: "+filepath.Join(l.tests, ".wippy"), "state_dir: "+filepath.Join(root, ".wippy"))
		document, err := yamlload.Parse([]byte(rewritten))
		if err != nil {
			return "", fmt.Errorf("%s: %w", index, err)
		}
		changed, err := declareDeadlines(document, measured, suites)
		if err != nil {
			return "", err
		}
		if strings.HasPrefix(index, lua+string(os.PathSeparator)) {
			wrapper, err := filepath.Rel(filepath.Dir(index), filepath.Join(lua, "support/hygiene/wrapper.lua"))
			if err != nil {
				return "", err
			}
			changed = wrapSuites(document, "file://"+wrapper) || changed
		}
		if changed {
			data, err := yamlload.Marshal(document)
			if err != nil {
				return "", err
			}
			rewritten = string(data)
		}
		if rewritten != string(value) {
			if err := os.WriteFile(index, []byte(rewritten), 0o644); err != nil {
				return "", err
			}
		}
	}
	if err := edit(filepath.Join(composition, "src/_index.yaml"), "gateway_listener", func(e *yamlload.Node) {
		yamlload.Set(e, "addr", address)
	}); err != nil {
		return "", err
	}
	if err := edit(filepath.Join(composition, "src/gateway/api/_index.yaml"), "gateway_endpoint", func(e *yamlload.Node) {
		yamlload.Set(yamlload.Child(e, "data"), "address", address)
	}); err != nil {
		return "", err
	}
	if err := edit(filepath.Join(composition, "src/gateway/security/_index.yaml"), "readiness_policy", func(e *yamlload.Node) {
		yamlload.Set(yamlload.Child(e, "policy"), "expression",
			`(action == "http_client.private_ip" && resource == "127.0.0.1") || `+
				`(action == "http_client.request" && resource == "http://`+address+`/ready")`)
	}); err != nil {
		return "", err
	}
	guard, err := os.Executable()
	if err != nil {
		return "", err
	}
	if err := os.Symlink(guard, filepath.Join(root, guardPath)); err != nil {
		return "", err
	}
	// A suite's HOME and TMPDIR lie beside the shard's workspace, so the folders
	// its node serves hold no private folder of the node's but its own.
	scratch := root + "-scratch"
	if err := os.Mkdir(scratch, 0o755); err != nil {
		return "", err
	}
	for _, directory := range []string{"home/.claude", "tmp", "bin"} {
		if err := os.MkdirAll(filepath.Join(scratch, directory), 0o755); err != nil {
			return "", err
		}
	}
	if err := os.WriteFile(filepath.Join(scratch, "home/.claude/.credentials.json"), nil, 0o644); err != nil {
		return "", err
	}
	return scratch, os.Symlink(filepath.Join(root, "fixtures/harness/bin/claude"), filepath.Join(scratch, "bin/absolute-claude"))
}

// workspace copies the composition while no run rebuilds it.
func (l layout) workspace(root, address string, identities []string, measured costs) (string, error) {
	lock, err := os.OpenFile(filepath.Join(l.tests, ".wippy/composition.lock"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o666)
	if err != nil {
		return "", err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_SH); err != nil {
		return "", err
	}
	return l.copyWorkspace(root, address, identities, measured)
}
