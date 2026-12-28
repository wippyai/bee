-- SPDX-License-Identifier: MIT
local security = require("security")
local store = require("store")
local bounds = require("bounds")
local M = {}
type Reply = {ok: boolean, code: string?, entry: unknown?}
local READ = "bee.diagnostics.read"
local RECORD = "bee.diagnostics.record"

function M.record(value: unknown): Reply
    if not security.can(RECORD, store.RESOURCE) then return {ok = false, code = "DENIED"} end
    local request = bounds.object(value)
    local subject = request and store.subject(request.kind, request.id)
    local stage = request and bounds.line(request.stage, 64)
    local cause = request and request.cause
    if not subject or not stage or type(cause) ~= "string" then return {ok = false, code = "INVALID"} end
    local kept = store.record(subject, stage, cause)
    if not kept then return {ok = false, code = "STORAGE"} end
    return {ok = true}
end

function M.read(value: unknown): Reply
    if not security.can(READ, store.RESOURCE) then return {ok = false, code = "DENIED"} end
    local request = bounds.object(value)
    local subject = request and store.subject(request.kind, request.id)
    if not subject then return {ok = false, code = "INVALID"} end
    local entry, problem = store.newest(subject)
    if problem then return {ok = false, code = "STORAGE"} end
    return {ok = true, entry = entry}
end
return M
