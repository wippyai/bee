// SPDX-License-Identifier: MIT

package hive

import (
	lua "github.com/wippyai/go-lua"
	"github.com/wippyai/go-lua/types/io"
	"github.com/wippyai/go-lua/types/typ"
	luaapi "github.com/wippyai/runtime/api/runtime/lua"
	"github.com/wippyai/runtime/runtime/security"
)

const (
	// ReadAction is the permission to read this machine's name.
	ReadAction = "machinename.read"
	// RenameAction is the permission to rename this machine.
	RenameAction = "machinename.rename"
	// machineResource is the resource both actions apply to.
	machineResource = "machine"
)

// MachineModule tells a node the name of the machine it runs on and renames
// it. The name lives in the machine's hive record, which every node of the
// machine shares.
var MachineModule = &luaapi.ModuleDef{
	Name: "machinename", Description: "The name of the machine a node runs on",
	Class: []string{luaapi.ClassIO, luaapi.ClassNondeterministic},
	Build: buildMachineModule, Types: machineModuleTypes,
}

func buildMachineModule() (*lua.LTable, []luaapi.YieldType) {
	module := lua.CreateTable(0, 2)
	module.RawSetString("info", lua.LGoFunc(machineInfo))
	module.RawSetString("rename", lua.LGoFunc(machineRename))
	module.Immutable = true
	return module, nil
}

func denied(l *lua.LState, action string) bool {
	if security.IsAllowed(l.Context(), action, machineResource, nil) {
		return false
	}
	l.Push(lua.LNil)
	l.Push(lua.NewLuaError(l, "machine name access is not permitted").WithKind(lua.PermissionDenied).WithRetryable(false))
	return true
}

// machineInfo() returns {id, name, hive}: the machine's id and name, and
// whether it has a hive. A machine without a hive is named by its host name
// and has no id.
func machineInfo(l *lua.LState) int {
	if denied(l, ReadAction) {
		return 2
	}
	dir, err := Dir()
	if err != nil {
		l.Push(lua.LNil)
		l.Push(lua.WrapErrorWithLua(l, err, "locate hive"))
		return 2
	}
	hive, err := ReadHive(dir)
	if err != nil {
		l.Push(lua.LNil)
		l.Push(lua.WrapErrorWithLua(l, err, "read hive"))
		return 2
	}
	info := l.CreateTable(0, 3)
	if hive == nil {
		info.RawSetString("id", lua.LString(""))
		info.RawSetString("name", lua.LString(hostName()))
		info.RawSetString("hive", lua.LFalse)
	} else {
		name := hive.Name
		if name == "" {
			name = hostName()
		}
		info.RawSetString("id", lua.LString(hive.Machine))
		info.RawSetString("name", lua.LString(name))
		info.RawSetString("hive", lua.LTrue)
	}
	l.Push(info)
	return 1
}

// machineRename(name, live) renames the machine, or returns nil and the
// reason; live lists the names the running hive reports for other machines.
func machineRename(l *lua.LState) int {
	name := l.CheckString(1)
	var live []string
	if names, ok := l.Get(2).(*lua.LTable); ok {
		names.ForEach(func(_, value lua.LValue) {
			if text, ok := value.(lua.LString); ok {
				live = append(live, string(text))
			}
		})
	}
	if denied(l, RenameAction) {
		return 2
	}
	dir, err := Dir()
	if err == nil {
		err = Rename(dir, name, live)
	}
	if err != nil {
		l.Push(lua.LNil)
		l.Push(lua.WrapErrorWithLua(l, err, "rename machine"))
		return 2
	}
	l.Push(lua.LTrue)
	return 1
}

func machineModuleTypes() *io.Manifest {
	manifest := io.NewManifest("machinename")
	info := typ.NewRecord().Field("id", typ.String).Field("name", typ.String).Field("hive", typ.Boolean).Build()
	manifest.SetExport(typ.NewInterface("machinename", []typ.Method{
		{Name: "info", Type: typ.Func().Returns(typ.NewOptional(info), typ.NewOptional(typ.LuaError)).Build()},
		{Name: "rename", Type: typ.Func().Param("name", typ.String).Param("live", typ.NewOptional(typ.NewArray(typ.String))).Returns(typ.NewOptional(typ.Boolean), typ.NewOptional(typ.LuaError)).Build()},
	}))
	return manifest
}
