-- SPDX-License-Identifier: MIT
-- Reads a cause the way the person's shell does: through the read function
-- with a scope holding bee.diagnostics.read.
local funcs = require("funcs")
local authority = require("authority")
local bounds = require("bounds")
local M = {}
type Entry = {stage: string, cause: string, truncated: boolean}
function M.entry(kind: string, id: string): Entry?
    local reply, problem = funcs.new():with_scope(authority.scope({"bee.tests.diagnostics:reader_policy"}))
        :call("bee.diagnostics:read", {kind = kind, id = id})
    assert(not problem, tostring(problem))
    local answered = assert(bounds.object(reply))
    assert(answered.ok == true, "the cause is not readable: " .. tostring(answered.code))
    local held = bounds.object(answered.entry)
    if not held then return nil end
    return {stage = tostring(held.stage), cause = tostring(held.cause), truncated = held.truncated == true}
end
-- attempt answers the newest cause kept for an attempt.
function M.attempt(id: string): string?
    local held = M.entry("attempt", id)
    return held and held.cause
end
return M
