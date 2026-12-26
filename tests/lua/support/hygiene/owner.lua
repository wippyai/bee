local system = require("system")
local time = require("time")
local registry = require("registry")
local process = require("process")
local sql = require("sql")
local bounds = require("bounds")
local supervision = require("supervision")
local processes = require("processes")
local owner_observer = require("owner_observer")
local events = require("events")
local exec = require("exec")
local json = require("json")
type Object = {[string]: unknown}
type Snapshot = {processes: {[string]: Object}, names: {[string]: string}, entries: {[string]: boolean}, pending: {[string]: boolean}, owners: {[string]: boolean}, services: {[string]: boolean}?}
local CREDENTIAL_SOURCES = "bee.credentials.env:credential_sources"
local M = {}
M.Snapshot = Snapshot

local function os_processes(): {[string]: Object}
    local executor = assert(exec.get("bee.tests.support.hygiene:executor"))
    local child = assert(executor:exec("python3 lua/support/hygiene/process_guard.py snapshot"))
    local stdout = assert(child:stdout_stream())
    assert(child:start())
    local output = ""
    while true do
        local chunk = stdout:read(4096)
        if not chunk or chunk == "" then break end
        output = output .. chunk
    end
    local result = assert(child:wait())
    stdout:close()
    executor:release()
    assert(result == 0, "OS process inspection failed")
    local rows = assert(bounds.object(assert(json.decode(output))))
    local processes: {[string]: Object} = {}
    for pid, actor in pairs(rows) do processes[pid] = assert(bounds.object(actor)) end
    return processes
end

local function sync_idle()
    local replies = assert(process.listen("bee.test.hygiene.sync", {message = true}))
    local peer = tostring(assert(process.registry.lookup("bee.sync", process.registry.LOCAL)))
    assert(process.send(peer, "bee.test.sync.idle", {topic = "bee.test.hygiene.sync"}))
    local reply = assert((replies:receive()))
    assert(tostring(reply:from()) == peer)
    process.unlisten(replies)
end

local function snapshot(): Snapshot
    local value: Snapshot = {processes = os_processes(), names = {}, entries = {}, pending = {}, owners = {}, services = {}}
    for _, host in ipairs(assert(system.hosts.list())) do
        for _, actor in ipairs(assert(system.hosts.processes(host.id))) do
            value.processes[actor.pid] = {source = actor.source, parent = actor.parent}
        end
    end
    for _, entry in ipairs(assert(registry.find({}))) do
        value.entries[entry.id] = true
        if entry.kind == "process.service" then
            local data = assert(bounds.object(entry.data))
            if type(data.process) == "string" then assert(value.services)[data.process] = true end
        end
    end
    local function registered(name: string)
        local pid = process.registry.lookup(name, process.registry.LOCAL)
        if pid then value.names[name] = tostring(pid) end
    end
    for _, entry in ipairs(assert(registry.find({["meta.type"] = "bee.process.demand"}))) do
        local spec = assert(bounds.object(entry.meta.demand))
        registered(assert(bounds.id(spec.name)))
        local current = assert(system.supervisor.state(entry.id))
        if current.status == "running" or current.status == "starting" then value.owners[entry.id] = true end
    end
    local db = assert(sql.get("bee:db"))
    for _, row in ipairs(assert(db:query("SELECT attempt_id FROM bee_placement_attempts"))) do
        registered("bee.harness.carrier/" .. tostring(row.attempt_id))
    end
    for _, row in ipairs(assert(db:query("SELECT session_ref FROM bee_sessions"))) do
        registered("bee.session.window/" .. tostring(row.session_ref))
    end
    local queries = {
        tests = "SELECT run_id AS id FROM bee_node_test_runs WHERE state IN ('pending','running')",
        receipts = "SELECT receipt_key AS id FROM bee_hive_receipts WHERE reply_json IS NULL",
        subscriptions = "SELECT subscription_id AS id FROM bee_thread_subscriptions WHERE closed_at IS NULL",
        intervals = "SELECT session_ref || '/' || trait_id || '/' || generation AS id FROM bee_session_trait_intervals WHERE end_sequence IS NULL",
        hooks = "SELECT invocation_id AS id FROM bee_session_hook_invocations WHERE state='pending'",
        approvals = "SELECT approval_id AS id FROM bee_approval_requests WHERE state='pending' AND workspace_id IN (SELECT id FROM bee_node_workspaces)",
        hub_changes = "SELECT approval_id AS id FROM bee_gateway_hub_changes",
    }
    for name, query in pairs(queries) do
        for _, row in ipairs(assert(db:query(query))) do value.pending[name .. ":" .. tostring(row.id)] = true end
    end
    for _, kind in ipairs({"native", "docker"}) do
        for _, row in ipairs(assert(supervision.rows(db, kind, math.maxinteger))) do
            value.pending["placement:" .. tostring(row.attempt_id)] = true
        end
    end
    db:release()
    return value
end

M.snapshot = snapshot

-- retire waits until every demand owner outside the baseline is retired: the
-- Hive supervisor acknowledges the owner absent, which it is not while a start
-- it commanded is in flight, its service is dormant and nothing holds its name.
-- It reports whether an owner ran meanwhile, since that owner's work can wake
-- another. waiting is told each owner it asks the Hive supervisor about.
function M.retire(baseline: Snapshot, reported: {[string]: boolean}, updates: events.Subscription, waiting: ((string) -> ())?): boolean
    local ran = false
    for _, entry in ipairs(assert(registry.find({["meta.type"] = "bee.process.demand"}))) do
        if not baseline.owners[entry.id] and not reported["demand owner " .. entry.id] then
            local spec = assert(bounds.object(entry.meta.demand))
            local name = assert(bounds.id(spec.name))
            local before = assert(system.supervisor.state(entry.id))
            if process.registry.lookup(name, process.registry.LOCAL) or before.status == "running" or before.status == "starting" or before.status == "stopping" then ran = true end
            if waiting then waiting(entry.id) end
            owner_observer.stopped(entry.id, name, updates)
            if assert(system.supervisor.state(entry.id)).started_at ~= before.started_at then ran = true end
        end
    end
    return ran
end

-- owner_processes names the processes in after, absent from before, that run a
-- demand owner's process entry. A host lists such a process while it starts or
-- finishes exiting, when its service already reads stopped.
function M.owner_processes(before: {[string]: Object}, after: {[string]: Object}, sources: {[string]: boolean}): {string}
    local pids: {string} = {}
    for pid, actor in pairs(after) do
        if not before[pid] and sources[tostring(actor.source)] then pids[#pids + 1] = pid end
    end
    table.sort(pids)
    return pids
end

local function owner_sources(): {[string]: boolean}
    local sources: {[string]: boolean} = {}
    for _, entry in ipairs(assert(registry.find({["meta.type"] = "bee.process.demand"}))) do
        local data = assert(bounds.object(entry.data))
        if type(data.process) == "string" then sources[data.process] = true end
    end
    return sources
end

local function owner_names(): {[string]: string}
    local names: {[string]: string} = {}
    for _, entry in ipairs(assert(registry.find({["meta.type"] = "bee.process.demand"}))) do
        names[entry.id] = assert(bounds.id(assert(bounds.object(entry.meta.demand)).name))
    end
    return names
end

-- caught_owner reports whether after was read while a demand owner outside the
-- baseline ran or held its name. A snapshot reads the name before the service
-- state, so an owner that stops between the two leaves only its name in it.
-- names maps each owner's service to the name it holds.
function M.caught_owner(before: Snapshot, after: Snapshot, reported: {[string]: boolean}, names: {[string]: string}): boolean
    for id, name in pairs(names) do
        if after.owners[id] and not before.owners[id] and not reported["demand owner " .. id] then return true end
        if after.names[name] and not before.names[name] and not reported["name " .. name] then return true end
    end
    return false
end

-- await_exit returns once each process has ended, as its monitor reports.
function M.await_exit(pids: {string})
    local lifecycle = assert(process.events())
    local waiting: {[string]: boolean} = {}
    for _, pid in ipairs(pids) do
        local observed, problem = process.monitor(pid)
        if observed then waiting[pid] = true else assert(processes.vanished(problem), tostring(problem)) end
    end
    while next(waiting) do
        local event = assert((lifecycle:receive()))
        assert(event.kind ~= process.event.CANCEL, "owner exit observation cancelled")
        if event.kind == process.event.MONITOR_DOWN or event.kind == process.event.EXIT or event.kind == process.event.LINK_DOWN then
            local from = tostring(event.from)
            if waiting[from] then waiting[from] = nil; process.unmonitor(from) end
        end
    end
end

function M.compare(before: Snapshot, after: Snapshot, reported: {[string]: boolean}?): {string}
    local leaks: {string} = {}
    local used: {[string]: boolean} = {}
    for pid in pairs(after.processes) do if before.processes[pid] then used[pid] = true end end
    for pid, actor in pairs(after.processes) do
        local prior = before.processes[pid]
        if not prior then
            for previous_pid, previous in pairs(before.processes) do
                if not used[previous_pid] and previous.source == actor.source and (previous.parent == actor.parent or (before.services and before.services[tostring(actor.source)])) then
                    prior = previous
                    used[previous_pid] = true
                    break
                end
            end
        end
        if not prior then leaks[#leaks + 1] = "process " .. tostring(actor.source) .. " " .. pid end
    end
    for name in pairs(after.names) do if not before.names[name] then leaks[#leaks + 1] = "name " .. name end end
    for name in pairs(after.entries) do if not before.entries[name] then leaks[#leaks + 1] = "registry " .. name end end
    for name in pairs(after.pending) do if not before.pending[name] then leaks[#leaks + 1] = "pending " .. name end end
    for name in pairs(after.owners) do if not before.owners[name] then leaks[#leaks + 1] = "demand owner " .. name end end
    table.sort(leaks)
    if reported then
        local present: {[string]: boolean} = {}
        local fresh: {string} = {}
        for _, leak in ipairs(leaks) do
            present[leak] = true
            if not reported[leak] then fresh[#fresh + 1] = leak end
        end
        local retired: {string} = {}
        for leak in pairs(reported) do if not present[leak] then retired[#retired + 1] = leak end end
        for _, leak in ipairs(retired) do reported[leak] = nil end
        for leak in pairs(present) do reported[leak] = true end
        return fresh
    end
    return leaks
end

-- rewritten names each row present in both snapshots whose content differs: a
-- suite that changes a row it did not create alters what every later suite
-- reads.
function M.rewritten(before: {[string]: string}, after: {[string]: string}): {string}
    local names: {string} = {}
    for id, digest in pairs(before) do
        if after[id] and after[id] ~= digest then names[#names + 1] = "rewritten " .. id end
    end
    table.sort(names)
    return names
end

-- shared_rows are the approval grants and the host credential sources, which
-- every suite of a shard reads and bounds in number.
local function shared_rows(): {[string]: string}
    local db = assert(sql.get("bee:db"))
    local rows: {[string]: string} = {}
    for _, row in ipairs(assert(db:query("SELECT grant_id, until_ms, subject_json, scope_json, terms_json FROM bee_approval_grants"))) do
        rows["grant " .. tostring(row.grant_id)] = tostring(row.until_ms) .. "|" .. tostring(row.subject_json) .. "|" .. tostring(row.scope_json) .. "|" .. tostring(row.terms_json)
    end
    db:release()
    local sources = assert(registry.get(CREDENTIAL_SOURCES))
    rows[CREDENTIAL_SOURCES] = assert(json.encode(sources.data))
    return rows
end

function M.reply(peer: string, leaks: {string})
    local sent, problem = process.send(peer, "bee.test.hygiene.reply", {leaks = leaks})
    assert(sent or processes.vanished(problem), tostring(problem))
end

function M.main()
    assert(process.registry.register("bee.test.hygiene", process.pid(), process.registry.LOCAL))
    local requests = assert(process.listen("bee.test.hygiene", {message = true}))
    local updates = assert(events.subscribe("supervisor", "service.update"))
    while assert(system.supervisor.state("bee:changes")).status ~= "running" do
        assert(updates:channel():receive(), "change source startup ended")
    end
    updates:close()
    local baseline: Snapshot? = nil
    local begun: {[string]: string} = {}
    local reported: {[string]: boolean} = {}
    while true do
        local message = assert((requests:receive()))
        local request = assert(bounds.object(message:payload():data()))
        if not baseline then
            local db = assert(sql.get("bee.tests.support.hygiene:db"))
            assert(db:execute("CREATE TABLE bee_test_suite_timings (entry_id TEXT PRIMARY KEY, seconds REAL NOT NULL, leaks_json TEXT NOT NULL, snapshots_json TEXT NOT NULL, body_seconds REAL NOT NULL, hygiene_seconds REAL NOT NULL)"))
            assert(db:execute("CREATE TABLE bee_test_memory_sessions (session TEXT PRIMARY KEY, owner TEXT NOT NULL, workspace TEXT NOT NULL)"))
            assert(db:execute("CREATE TABLE bee_test_memory_bindings (binding_id TEXT PRIMARY KEY, session TEXT NOT NULL)"))
            db:release()
            sync_idle()
            baseline = snapshot()
        end
        if request.operation == "begin" then begun = shared_rows() end
        local inspected = time.now()
        local after: Snapshot? = nil
        if request.operation == "check" then
            local updates = assert(events.subscribe("supervisor", "service.update"))
            while true do
                -- Restoring registry entries can queue Sync work that wakes a
                -- demand service. Settle it before deciding children are idle.
                sync_idle()
                after = snapshot()
                local live = M.owner_processes(assert(baseline).processes, after.processes, owner_sources())
                local ran = M.retire(assert(baseline), reported, updates)
                M.await_exit(live)
                if not ran and #live == 0 and not M.caught_owner(assert(baseline), after, reported, owner_names()) then break end
            end
            updates:close()
        end
        local leaks = after and M.compare(assert(baseline), after, reported) or {}
        if after then
            for _, name in ipairs(M.rewritten(begun, shared_rows())) do leaks[#leaks + 1] = name end
        end
        if request.operation == "check" then
            local identity, elapsed, body_elapsed = request.identity, request.elapsed, request.body_elapsed
            assert(type(identity) == "string" and type(elapsed) == "number" and type(body_elapsed) == "number")
            local db = assert(sql.get("bee.tests.support.hygiene:db"))
            local total = elapsed + time.now():sub(inspected):milliseconds() / 1000
            assert(db:execute("INSERT INTO bee_test_suite_timings VALUES (?, ?, ?, ?, ?, ?)", {identity, total, assert(json.encode(leaks)), assert(json.encode({before = assert(baseline).processes, after = assert(after).processes})), body_elapsed, total - body_elapsed}))
            db:release()
        end
        M.reply(tostring(message:from()), leaks)
    end
end
return M
