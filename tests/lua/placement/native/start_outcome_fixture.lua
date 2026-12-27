-- SPDX-License-Identifier: MIT
-- Runners and a window whose start ends early, each through placement's own
-- code. The raising runner is the real one with an executor that raises.
local process = require("process")
local runner = require("runner")
local runs = require("run")
local window = require("window")
local executors = require("executor")
local operations = require("operations")
local store = require("store")
local bounds = require("bounds")
local M = {}
M.CRASH = "fixture executor crashed while it prepared"
local function raising(): executors.Executor
    local broken = {}
    for name, value in pairs(executors) do broken[name] = value end
    broken.prepare = function() error(M.CRASH) end
    return broken :: executors.Executor
end
function M.raising_runner(attempt_id: string, starter: string, reply_topic: string, gateway_binding: string?, key: string?)
    return runner.main(attempt_id, starter, reply_topic, gateway_binding, key, raising())
end
function M.start(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:raising_runner")
end
-- claimed is a runner outside the runner service, so the case that owns it
-- decides when its end is observed. It raises the cause it is sent, and until
-- then lives to be killed.
function M.claimed(attempt_id: string, owner: string)
    local ends = assert(process.listen("bee.test.outcome.raise", {message = true}))
    local claimed, _, refused = runs.claim(attempt_id, executors, "claim", "unadopted fixture runner")
    assert(claimed, refused)
    local run: runs.Run = claimed
    assert(process.send(owner, "bee.test.outcome.claimed", {attempt_id = attempt_id}))
    local message = assert((ends:receive()))
    local cause = tostring(message:payload():data())
    runs.settling(run, function() error(cause, 0) end)
end
-- open_window answers what the window's caller is left with when opening
-- raises.
function M.open_window(value: unknown): {raised: string, state: string, failure: string?}
    local object = assert(bounds.object(value))
    local id = assert(bounds.id(object.attempt_id))
    local ok, failure = pcall(function()
        local _, refused = window.open_local(id, {width = 80, height = 24, term = "xterm"}, raising())
        return refused
    end)
    assert(not ok, "the window answered: " .. tostring(failure))
    local db = assert(store.open())
    local attempt = assert(store.attempt(db, id))
    db:release()
    return {raised = tostring(failure), state = attempt.execution_state, failure = attempt.start_failure}
end
return M
