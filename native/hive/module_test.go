// SPDX-License-Identifier: MIT

package hive

import (
	"testing"

	"github.com/stretchr/testify/require"
	lua "github.com/wippyai/go-lua"
	"github.com/wippyai/runtime/api/attrs"
	ctxapi "github.com/wippyai/runtime/api/context"
	"github.com/wippyai/runtime/api/process"
	secapi "github.com/wippyai/runtime/api/security"
	"github.com/wippyai/runtime/runtime/lua/engine"
)

type moduleScope struct {
	secapi.Scope
	allowed map[string]bool
}

func (s moduleScope) Evaluate(_ secapi.Actor, action, _ string, _ attrs.Bag) secapi.Result {
	if s.allowed[action] {
		return secapi.Allow
	}
	return secapi.Deny
}

func runMachineScript(t *testing.T, script string, allowed ...string) error {
	t.Helper()
	granted := map[string]bool{}
	for _, action := range allowed {
		granted[action] = true
	}
	ctx, _ := ctxapi.OpenFrameContext(ctxapi.NewRootContext())
	require.NoError(t, secapi.SetActor(ctx, secapi.Actor{ID: "node"}))
	require.NoError(t, secapi.SetScope(ctx, moduleScope{allowed: granted}))
	p, err := engine.NewProcess(engine.WithScript(script, "machine-test.lua"), engine.WithModuleBinder(func(l *lua.LState) error {
		engine.LoadModuleDef(l, MachineModule)
		return nil
	}))
	require.NoError(t, err)
	t.Cleanup(p.Close)
	require.NoError(t, p.Init(ctx, "", nil))
	var out process.StepOutput
	return p.Step(nil, &out)
}

func TestMachineModuleReportsTheHostNameWithoutAHive(t *testing.T) {
	isolatedConfig(t)
	script := `local info, err = machinename.info(); assert(err == nil, tostring(err))
assert(info.name == "` + hostName() + `"); assert(info.id == ""); assert(info.hive == false); return true`
	require.NoError(t, runMachineScript(t, script, ReadAction))
}

func TestMachineModuleReportsAndRenamesTheHivesMachine(t *testing.T) {
	dir := isolatedConfig(t)
	hive, err := Ensure(dir)
	require.NoError(t, err)
	script := `local info = assert(machinename.info()); assert(info.id == "` + hive.Machine + `"); assert(info.hive == true)
assert(machinename.rename("desk")); assert(machinename.info().name == "desk"); return true`
	require.NoError(t, runMachineScript(t, script, ReadAction, RenameAction))
	read, err := ReadHive(dir)
	require.NoError(t, err)
	require.Equal(t, "desk", read.Name)
}

func TestMachineModuleRefusesANameTheLiveHiveHolds(t *testing.T) {
	dir := isolatedConfig(t)
	_, err := Ensure(dir)
	require.NoError(t, err)
	script := `local done, err = machinename.rename("Lab", {"lab"}); assert(done == nil and tostring(err):find("already names another machine")); return true`
	require.NoError(t, runMachineScript(t, script, ReadAction, RenameAction))
}

func TestMachineModuleRefusesWithoutPermissionAndInvalidNames(t *testing.T) {
	dir := isolatedConfig(t)
	_, err := Ensure(dir)
	require.NoError(t, err)
	require.NoError(t, runMachineScript(t, `local info, err = machinename.info(); assert(info == nil and err ~= nil); return true`))
	require.NoError(t, runMachineScript(t, `local done, err = machinename.rename("desk"); assert(done == nil and err ~= nil); return true`, ReadAction))
	require.NoError(t, runMachineScript(t, `local done, err = machinename.rename(" "); assert(done == nil and err ~= nil); return true`, ReadAction, RenameAction))
}
