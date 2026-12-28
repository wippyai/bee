-- SPDX-License-Identifier: MIT
local security = require("security")
local events = require("events")
local logger = require("logger")
local store = require("store")
local bounds = require("bounds")
local M = {}
type Reply = {ok: boolean, code: string?, entries: unknown?, unseen: boolean?}
local READ = "bee.diagnostics.read"
local RECORD = "bee.diagnostics.record"

function M.record(value: unknown): Reply
    if not security.can(RECORD, store.RESOURCE) then return {ok = false, code = "DENIED"} end
    local request = bounds.object(value)
    local subject = request and store.subject(request.kind, request.id)
    local stage = request and bounds.line(request.stage, 64)
    local label = request and bounds.line(request.label, store.MAX_LINE_BYTES)
    local reason = request and bounds.line(request.reason, store.MAX_LINE_BYTES)
    local cause = request and request.cause
    if not subject or not stage or not label or not reason or type(cause) ~= "string" then return {ok = false, code = "INVALID"} end
    local kept = store.record(subject, {stage = stage, label = label, reason = reason, cause = cause})
    if not kept then return {ok = false, code = "STORAGE"} end
    -- The node's own shell raises its notice. A producer that announces the
    -- failure itself says so.
    if request.announced ~= true then
        local sent = events.send("bee.attention", "failure.kept", subject.id, {subject = subject.id})
        if not sent then logger:error("A kept failure raised no notice", {kind = subject.kind, id = subject.id}) end
    end
    return {ok = true}
end

-- recent answers the kept failures. With summary it answers only whether any
-- is new to the person; with seen the person has opened the list.
function M.recent(value: unknown): Reply
    if not security.can(READ, store.RESOURCE) then return {ok = false, code = "DENIED"} end
    local request = bounds.object(value)
    if request and request.summary == true then
        local unseen, unread = store.unseen()
        if unread then return {ok = false, code = "STORAGE"} end
        return {ok = true, unseen = unseen == true}
    end
    local entries, problem = store.recent(request ~= nil and request.seen == true)
    if problem then return {ok = false, code = "STORAGE"} end
    return {ok = true, entries = entries}
end
return M
