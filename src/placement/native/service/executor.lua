-- SPDX-License-Identifier: MIT
-- An executor is the only difference between placements: command, child name,
-- stop and cleanup. The runner does the rest.
-- This executor runs host processes.
local exec = require("exec")
local sql = require("sql")
local types = require("types")
local store = require("store")
local service = require("service")
local resources = require("resources")
local executable = require("executable")
local materialization = require("materialization")
local observer = require("observer")
type Mount = {source: string, target: string, read_only?: boolean}
type Options = {work_dir?: string, env?: {[string]: string}, process_group?: boolean, mounts?: {Mount}}
-- input_given: the command carries the whole input; release and stop belong to
-- what runs beside the child.
type Ready = {runtime: exec.Executor, argv: {string}, options: Options, input_given: boolean?, release: (() -> ())?, stop: (() -> ())?}
type Executor = {
    kind: "native" | "docker",
    binding: string,
    -- The provider home as the child sees it, when not the host's.
    home: string?,
    prepare: (sql.DB, types.Spec, materialization.Prepared, boolean) -> (Ready?, string?),
    identify: (types.Spec, integer?, boolean) -> (store.Facts?, string?),
    -- Ends the child before its terminal closes.
    stop: ((types.Attempt) -> (boolean, string?))?,
    -- Whether nothing of the child can write.
    gone: (types.Spec) -> (boolean, string?),
    -- Cleans an ended attempt; whole means nothing else will.
    cleanup: (types.Attempt, boolean) -> (boolean, string?),
}
local function prepare(db: sql.DB, spec: types.Spec, prepared: materialization.Prepared, terminal: boolean): (Ready?, string?)
    local function note(kind: string, detail: string) store.transition(db, spec.attempt_id, {change = "note", evidence = {kind = kind, detail = detail}}) end
    local runtime_ref, runtime_error = resources.executor()
    local runtime
    if runtime_ref then runtime, runtime_error = exec.get(runtime_ref) end
    if not runtime then
        note("executor.failed", tostring(runtime_error))
        return nil, "executor unavailable: " .. tostring(runtime_error)
    end
    -- A measurement mismatch refuses the start on record.
    if spec.executable then
        local verified, changed = executable.verify(spec.launch.executable, spec.executable)
        if not verified then
            note("executable.changed", tostring(changed))
            runtime:release()
            return nil, changed or "executable changed"
        end
        note("executable.measured", verified.revision .. " " .. verified.kind .. " digest " .. verified.digest .. " size " .. tostring(verified.size)
            .. (verified.identity and ", file identity unchanged" or ""))
    end
    local observed: observer.Handle? = nil
    if terminal then
        local called, handle = pcall(function()
            return observer.start(spec, runtime, prepared.arguments, prepared.working_directory, prepared.environment, note)
        end)
        if called then observed = handle else note("observer.failed", "observer setup failed: " .. tostring(handle) .. "; ordinary CLI launch continues") end
    end
    local argv: {string} = {spec.launch.executable}
    for _, argument in ipairs(observed and observed.arguments or prepared.arguments) do argv[#argv + 1] = argument end
    return {runtime = runtime, argv = argv, options = {work_dir = prepared.working_directory, env = prepared.environment},
        release = observed and observed.release or nil, stop = observed and observed.stop or nil}, nil
end
local M: Executor = {
    kind = "native", binding = "bee.placement.native.binding:binding", prepare = prepare,
    -- A group-leading child is named by its group; the claim recorded the boot.
    identify = function(_: types.Spec, pid: integer?, group: boolean): (store.Facts?, string?)
        return {pid = pid, pgid = group and pid or nil}, nil
    end,
    gone = function(_: types.Spec): (boolean, string?) return true, nil end,
    cleanup = function(attempt: types.Attempt, _: boolean): (boolean, string?)
        local reply = service.cleanup_attempt(attempt, true)
        return reply.ok, reply.error and reply.error.message or nil
    end,
}
return M
