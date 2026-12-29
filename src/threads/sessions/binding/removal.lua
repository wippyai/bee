-- MIT. Removal of a closed session: every owner forgets its state, then the
-- journal deletes the session. Thread and records go when history was asked and
-- the session holds the thread alone. The agent's files stay.
local bounds = require("bounds")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local journal = require("journal")
local replies = require("replies")
local session_store = require("session_store")
local M = {}

type Object = {[string]: unknown}

-- A function of this type forgets an owner's state of one removed session. It
-- takes {session, thread_id, owner_id, history} (history: the thread goes too)
-- and answers {ok, value} or {ok = false, error}; repeating it is safe.
M.FORGET = "bee.sessions.forget"

local function failure(target: string, raw: unknown, call_error: unknown): string?
    if call_error then return target .. ": " .. tostring(call_error) end
    local reply = bounds.object(raw)
    if not reply then return target .. " returned a malformed reply" end
    if reply.ok == true then return nil end
    local fault = bounds.object(reply.error)
    return target .. ": " .. tostring(fault and (fault.message or fault.code) or "refused")
end

-- Admitted forgetters in stable order.
local function forgetters(): ({string}?, string?)
    local found, find_error = registry.find({[".kind"] = "function.lua", ["meta.type"] = M.FORGET})
    if find_error or not found then return nil, "session forgetters are unreadable: " .. tostring(find_error) end
    local targets: {string} = {}
    for _, raw in ipairs(found) do
        local entry = bounds.object(raw)
        local id = entry and bounds.id(entry.id)
        if id then targets[#targets + 1] = id end
    end
    table.sort(targets)
    return targets, nil
end

-- Each forgetter runs as its owner, since placement answers only an attempt's
-- owner. Repeating it is safe.
function M.complete(stored: session_store.Description): string?
    local route: journal.Route = stored.route
    local actor, actor_error = security.new_actor(route.owner_id, {workspace_id = route.workspace_id})
    if not actor then return "session owner cannot be restored: " .. tostring(actor_error) end
    local targets, targets_error = forgetters()
    if not targets then return targets_error end
    for _, target in ipairs(targets) do
        local raw, call_error = funcs.new():with_actor(actor):call(target, {session = stored.session, thread_id = stored.thread_ref,
            owner_id = route.owner_id, history = stored.removal_history and not stored.thread_shared})
        local refused = failure(target, raw, call_error)
        if refused then return refused end
    end
    local removed = replies.write(function(tx, who) return session_store.delete(tx, who, stored.session, replies.derived("remove-final", stored.session)) end)
    return not removed.ok and (removed.message or "the session was not removed") or nil
end

return M
