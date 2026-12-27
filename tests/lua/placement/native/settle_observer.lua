-- SPDX-License-Identifier: MIT
-- The two observers of an ended runner, each in a call of its own.
local bounds = require("bounds")
local store = require("store")
local service = require("service")
local docker = require("docker")
local M = {}
function M.reconcile(value: unknown): {ok: boolean, message: string?}
    local object = assert(bounds.object(value))
    local id = assert(bounds.id(object.attempt_id))
    local db = assert(store.open())
    local attempt = assert(store.attempt(db, id))
    db:release()
    local reply = service.reconcile_attempt(attempt)
    return {ok = reply.ok, message = reply.error and reply.error.message}
end
function M.runner_ended(value: unknown): {ok: boolean, message: string?}
    local object = assert(bounds.object(value))
    service.runner_ended(assert(bounds.id(object.attempt_id)), assert(bounds.id(object.runner)), tostring(object.cause or "terminated by the case"))
    return {ok = true}
end
-- A supervision pass answers for every attempt it finds; a case reads only its
-- own.
function M.sweep(_: unknown): {ok: boolean, message: string?}
    service.sweep()
    return {ok = true}
end
function M.docker_sweep(_: unknown): {ok: boolean, message: string?}
    docker.sweep()
    return {ok = true}
end
return M
