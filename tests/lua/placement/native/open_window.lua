-- SPDX-License-Identifier: MIT
-- A window whose start raises, and what its caller is left with.
local window = require("window")
local raising = require("raising")
local store = require("store")
local bounds = require("bounds")
return {run = function(value: unknown): {raised: string, state: string, failure: string?}
    local object = assert(bounds.object(value))
    local id = assert(bounds.id(object.attempt_id))
    local ok, failure = pcall(function()
        local _, refused = window.open_local(id, {width = 80, height = 24, term = "xterm"}, raising.executor())
        return refused
    end)
    assert(not ok, "the window answered: " .. tostring(failure))
    local db = assert(store.open())
    local attempt = assert(store.attempt(db, id))
    db:release()
    return {raised = tostring(failure), state = attempt.execution_state, failure = attempt.start_failure}
end}
