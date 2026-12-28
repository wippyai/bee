-- SPDX-License-Identifier: MIT
-- Reads a cause the way the person's shell does: through the read function
-- with a scope holding bee.diagnostics.read.
local funcs = require("funcs")
local authority = require("authority")
local bounds = require("bounds")
local M = {}
type Entry = {kind: string, id: string, stage: string, label: string, reason: string, cause: string, truncated: boolean,
    recorded_at: integer}
function M.recent(): {Entry}
    local reply, problem = funcs.new():with_scope(authority.scope({"bee.tests.diagnostics:reader_policy"}))
        :call("bee.diagnostics:recent", {})
    assert(not problem, tostring(problem))
    local answered = assert(bounds.object(reply))
    assert(answered.ok == true, "the causes are not readable: " .. tostring(answered.code))
    local entries: {Entry} = {}
    for _, value in ipairs(assert(bounds.array(answered.entries, 256))) do
        local held = assert(bounds.object(value))
        entries[#entries + 1] = {kind = tostring(held.kind), id = tostring(held.id), stage = tostring(held.stage),
            label = tostring(held.label), reason = tostring(held.reason), cause = tostring(held.cause),
            truncated = held.truncated == true, recorded_at = assert(bounds.count(held.recorded_at))}
    end
    return entries
end
-- entry is the newest one kept for a subject.
function M.entry(kind: string, id: string): Entry?
    for _, held in ipairs(M.recent()) do
        if held.kind == kind and held.id == id then return held end
    end
    return nil
end
-- attempt answers the newest cause kept for an attempt.
function M.attempt(id: string): string?
    local held = M.entry("attempt", id)
    return held and held.cause
end
return M
