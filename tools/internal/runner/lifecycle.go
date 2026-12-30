// SPDX-License-Identifier: MIT

// Bee's declared completion dependencies are exercised in isolated native boots.

package runner

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/wippyai/bee/tools/internal/yamlload"
)

func (b bootRun) lifecycle(failing bool) (err error) {
	defer recovered(&err)
	id, err := runID()
	must(err)
	root := filepath.Join(b.root, id)
	application := filepath.Join(root, "application")
	copyTree(b.path("src"), filepath.Join(application, "src"))
	copyInto(b.path("wippy.yaml"), application)
	workspace := filepath.Join(root, "workspace")
	lua := filepath.Join(workspace, "lua")
	makeDirectory(lua)
	fixture := b.path("tests/lua/process")
	document := yamlFile(filepath.Join(fixture, "_index.yaml"))
	entries := keep(document, "boot_lifecycle_test", "lifecycle_gate", "lifecycle_observer")
	for _, entry := range entries {
		if yamlload.Text(entry, "name") == "boot_lifecycle_test" {
			yamlload.Set(yamlload.Get(entry, "meta"), "type", "test")
		}
		if failing && yamlload.Text(entry, "name") == "lifecycle_gate" {
			yamlload.Set(entry, "method", "failing_completion")
		}
	}
	entries = append(entries,
		yamlload.New(map[string]string{"name": "dependency", "kind": "ns.dependency", "component": "bee/bee", "version": "*"}),
		yamlload.New(map[string]any{"name": "lifecycle_policy", "kind": "security.policy",
			"policy": map[string]any{"actions": []string{"*"}, "resources": "*", "effect": "allow"}}))
	yamlload.Set(document, "entries", sequence(entries))
	writeYAML(filepath.Join(lua, "_index.yaml"), document)
	copyInto(filepath.Join(fixture, "boot_lifecycle_test.lua"), lua)
	indexPath := filepath.Join(application, "src/gov/service/_index.yaml")
	index := yamlFile(indexPath)
	recovery := entryNamed(index, "recovery_service")
	yamlload.Set(recovery, "process", "bee.tests.process:lifecycle_gate")
	yamlload.Set(yamlload.Get(recovery, "lifecycle"), "security",
		map[string]any{"policies": []string{"bee.tests.process:lifecycle_policy"}})
	writeYAML(indexPath, index)
	copyInto(b.path("tests/wippy.lock"), workspace)
	makeDirectory(filepath.Join(workspace, ".wippy"))
	must(os.Symlink(b.path("tests/.wippy/vendor"), filepath.Join(workspace, ".wippy/vendor")))
	writeYAML(filepath.Join(workspace, ".wippy.yaml"), b.configuration(application, "boot-lifecycle-"+id))
	home := filepath.Join(root, "home")
	must(os.Mkdir(home, 0o755))
	output, code := finished(workspace, nodeEnvironment(home, "", root, "", "2"), 30*time.Second, b.toolchain,
		"-c", "test", "--host", "bee:terminal", "--set", "security.strict_mode=true", "-o", "bee:terminal:hide_logs=false",
		"bee.tests.process:boot_lifecycle_test")
	log := filepath.Join(root, "output.log")
	put(log, []byte(output))
	if failing {
		check(code == 1, "%s", output)
		check(strings.Contains(output, `boot gate "bee.gov.service:recovery_service" failed`), "%s", output)
		check(strings.Contains(output, "injected boot completion failure"), "%s", output)
		check(!strings.Contains(output, "Native boot completion lifecycle"), "%s", output)
		fmt.Fprintln(b.out, "PASS: failing_completion fails boot before the test command runs")
	} else {
		check(code == 0, "%s", output)
		check(strings.Contains(output, "starts dependents only after the held recovery gate completes"), "%s", output)
		fmt.Fprintln(b.out, "PASS: boot_lifecycle_test holds Threads, Node and Hive until recovery completes")
	}
	relative, err := filepath.Rel(b.repo, log)
	must(err)
	fmt.Fprintln(b.out, "Proof:", relative)
	return nil
}

// BootLifecycle runs `[TOOLCHAIN]`: a passing and a failing boot completion.
func BootLifecycle(args []string) error {
	repo, err := os.Getwd()
	if err != nil {
		return err
	}
	toolchain := filepath.Join(repo, ".wippy/bin/wippy")
	if len(args) > 0 {
		if toolchain, err = absolute(args[0]); err != nil {
			return err
		}
	}
	b := bootRun{repo: repo, toolchain: toolchain, root: filepath.Join(repo, "tests/.wippy/boot-lifecycle"), out: os.Stdout}
	for _, failing := range []bool{false, true} {
		if err := b.lifecycle(failing); err != nil {
			return err
		}
	}
	return nil
}
