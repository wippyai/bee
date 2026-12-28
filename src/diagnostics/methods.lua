-- SPDX-License-Identifier: MIT
local security = require("security")
local funcs = require("funcs")
local events = require("events")
local logger = require("logger")
local store = require("store")
local bounds = require("bounds")
local M = {}
type Reply = {ok: boolean, code: string?, entries: unknown?, unseen: boolean?}
local READ = "bee.diagnostics.read"
local RECORD = "bee.diagnostics.record"

-- record is the ring's one writer: it keeps a cause, or notes how far the
-- person has been shown the list. Its entry runs it on a single worker.
function M.record(value: unknown): Reply
    local request = bounds.object(value)
    if request and request.opened ~= nil then
        if not security.can(READ, store.RESOURCE) then return {ok = false, code = "DENIED"} end
        local seq = bounds.count(request.opened)
        if not seq then return {ok = false, code = "INVALID"} end
        if not store.open_to(seq) then return {ok = false, code = "STORAGE"} end
        return {ok = true}
    end
    if not security.can(RECORD, store.RESOURCE) then return {ok = false, code = "DENIED"} end
    local subject = request and store.subject(request.kind, request.id)
    local stage = request and bounds.line(request.stage, store.MAX_STAGE_BYTES)
    local label = request and bounds.line(request.label, store.MAX_LINE_BYTES)
    local reason = request and bounds.line(request.reason, store.MAX_LINE_BYTES)
    local cause = request and request.cause
    if not request or not subject or not stage or not label or not reason or type(cause) ~= "string" then
        return {ok = false, code = "INVALID"}
    end
    if not store.append(subject, {stage = stage, label = label, reason = reason, cause = cause}) then
        return {ok = false, code = "STORAGE"}
    end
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
    local entries, newest, problem = store.recent()
    if problem then return {ok = false, code = "STORAGE"} end
    -- A mark that cannot be written leaves the list readable and its notice
    -- due.
    if request and request.seen == true and newest and newest > 0 then
        local reply, call_error = funcs.call("bee.diagnostics:record", {opened = newest})
        local marked = bounds.object(reply)
        if call_error or not marked or marked.ok ~= true then logger:warn("The opened list was not marked") end
    end
    return {ok = true, entries = entries}
end
return M
