-- SPDX-License-Identifier: MIT
local process = require("process")
local channel = require("channel")
local service = require("service")
local operations = require("operations")
local resources = require("resources")
local store = require("store")
local arrange = require("arrange")
local runs = require("run")
local executors = require("executor")
local protocol = require("protocol")
local bounds = require("bounds")
local M = {}
function M.start(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:startup_runner")
end
function M.main(attempt_id: string, starter: string, reply_topic: string, _binding: string?, _key: string?)
    local events = assert(process.events())
    local advances = assert(process.listen("bee.test.startup.advance", {message = true}))
    local controls = assert(process.listen(protocol.TOPIC_CONTROL, {message = true}))
    local adopted = assert(process.listen(resources.RUNNERS_ADOPTED, {message = true}))
    assert(process.send(assert(process.registry.lookup(resources.RUNNERS, process.registry.LOCAL)), resources.RUNNERS_ADOPT, {attempt_id = attempt_id}))
    assert((adopted:receive()))
    process.unlisten(adopted)
    local claimed, _, refused = runs.claim(attempt_id, executors, "claim", "controllable fixture")
    assert(claimed, refused)
    local run: runs.Run = claimed
    local db = run.db
    runs.settling(run, function()
        local function retire()
            local current = assert(store.attempt(db, attempt_id))
            if current.execution_state == "running" or current.execution_state == "starting" or current.execution_state == "stopping" then
                assert(arrange.put(db, attempt_id, {execution = "exited", cleanup = "complete",
                    fields = {exit_code = 0, exit_source = "runner"},
                    evidence = {kind = "test.fixture_retired", detail = "controllable fixture has no OS child"}}).ok)
            end
        end
        local row = assert(store.row(db, attempt_id))
        local control_token = row.control_token
        assert(process.send(starter, reply_topic, {ok = true, value = run.attempt}))
        local function status(message: process.Message, data: {[string]: unknown}): boolean
            if data.command ~= "status" then return false end
            assert(data.control_token == control_token and data.attempt_id == attempt_id and type(data.probe) == "string")
            local current = assert(store.attempt(db, attempt_id))
            assert(process.send(tostring(message:from()), protocol.TOPIC_STATUS, {attempt_id = attempt_id,
                generation = 1, probe = data.probe, execution = current.execution_state, eof_seen = 0,
                pending_outputs = 0, remembered_writes = 0, truncated = false}))
            return true
        end
        local cancelled = false
        local request = assert(store.spec(row))
        assert(type(row.recipient) == "string")
        assert(process.send(row.recipient, "bee.test.startup.pending", {attempt_id = attempt_id}))
        while true do
            local selected = channel.select({advances:case_receive(), controls:case_receive(), events:case_receive()})
            if selected.channel == events then
                retire()
                db:release()
                return
            elseif selected.channel == controls then
                local data = assert(bounds.object(selected.value:payload():data()))
                if status(selected.value, data) then
                elseif data.control_token == control_token and data.command == "stop" then
                    cancelled = true
                    assert(arrange.put(db, attempt_id, {execution = "exited", cleanup = "complete",
                        evidence = {kind = "child.not_started", detail = "explicit cancellation before child creation"}}).ok)
                    assert(process.send(row.recipient, "bee.test.startup.state", {attempt_id = attempt_id}))
                end
            else break end
        end
        if not cancelled then
            if request.launch.argv[1] == "exit" then
                error("fixture runner crashed before its child ran")
            elseif request.launch.argv[1] == "refuse" then
                assert(store.fail_start(db, attempt_id, "fixture daemon refused containers/create").ok)
                service.tell_carrier(attempt_id)
                db:release()
                return
            end
            local running = arrange.put(db, attempt_id, {execution = "running", evidence = {kind = "child.started", detail = "fixture runs"}})
            assert(running.ok, running.message)
            service.tell_carrier(attempt_id)
        end
        if request.launch.argv[1] == "closure" then
            local message: process.Message? = nil
            local closure: {[string]: unknown}? = nil
            while not message do
                local selected = channel.select({controls:case_receive(), events:case_receive()})
                assert(selected.ok, "closure control observation ended")
                if selected.channel == events then
                    if selected.value.kind == process.event.CANCEL then retire(); db:release(); return end
                else
                    local data = assert(bounds.object(selected.value:payload():data()))
                    if not status(selected.value, data) then
                        assert(data.control_token == control_token and data.command == "close_stdin")
                        message, closure = selected.value, data
                    end
                end
            end
            assert(process.send(row.recipient, "bee.test.closure.held", {}))
            while true do
                local selected = channel.select({advances:case_receive(), controls:case_receive(), events:case_receive()})
                assert(selected.ok, "closure release observation ended")
                if selected.channel == advances then break end
                if selected.channel == events then
                    if selected.value.kind == process.event.CANCEL then retire(); db:release(); return end
                else assert(status(selected.value, assert(bounds.object(selected.value:payload():data())))) end
            end
            assert(process.send(tostring(assert(message):from()), protocol.TOPIC_STDIN, {attempt_id = attempt_id,
                generation = 1, probe = assert(closure).probe, closed = true}))
        end
        while true do
            local selected = channel.select({controls:case_receive(), events:case_receive()})
            assert(selected.ok, "fixture retirement observation ended")
            if selected.channel == events then
                if selected.value.kind == process.event.CANCEL then break end
            else
                local data = assert(bounds.object(selected.value:payload():data()))
                if not status(selected.value, data) then
                    assert(data.control_token == control_token and data.command == "stop")
                    break
                end
            end
        end
        retire()
        db:release()
    end)
end
return M
