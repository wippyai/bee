-- SPDX-License-Identifier: MIT
-- The two observers of an ended runner, each in a call of its own.
local bounds = require("bounds")
local store = require("store")
local service = require("service")
local M = {}
function M.reconcile(value: unknown): service.Reply
    local object = assert(bounds.object(value))
    local id = assert(bounds.id(object.attempt_id))
    local db = assert(store.open())
    local attempt = assert(store.attempt(db, id))
    db:release()
    return service.reconcile_attempt(attempt)
end
function M.runner_ended(value: unknown): {ok: boolean, message: string?}
    local object = assert(bounds.object(value))
    service.runner_ended(assert(bounds.id(object.attempt_id)), assert(bounds.id(object.runner)), tostring(object.cause or "terminated by the case"))
    return {ok = true}
end
-- The sweeper's own pass, over every attempt it finds.
function M.sweep(_: unknown): service.Reply
    return service.sweep()
end
return M
