-- MIT. Placement evidence fixtures for interactive lifecycle authorization.
local security = require("security")
local funcs = require("funcs")
local sql = require("sql")
local M = {}
function M.exited(request: {[string]: unknown}): unknown
    return {ok = true, value = {attempt = {attempt_id = request.attempt_id, execution_state = "exited", exit_source = "fixture", cleanup_state = "complete"}}}
end
function M.running(request: {[string]: unknown}): unknown
    return {ok = true, value = {attempt = {attempt_id = request.attempt_id, execution_state = "running"}}}
end
function M.owner_running(request: {[string]: unknown}): unknown
    local actor = security.actor()
    if not actor or actor:id() ~= "bee.application:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:execution-owner" then
        return {ok = false, error = {code = "DENIED", message = "the attempt belongs to another owner"}}
    end
    return M.running(request)
end
function M.owner_stop(request: {[string]: unknown}): unknown
    return M.owner_running(request)
end
-- An agent process alive with no work of its own, and one still running a
-- background command.
function M.quiet(request: {[string]: unknown}): unknown
    return {ok = true, value = {attempt_id = request.attempt_id, alive = true, descendants = 0}}
end
function M.background(request: {[string]: unknown}): unknown
    return {ok = true, value = {attempt_id = request.attempt_id, alive = true, descendants = 1}}
end
-- An agent that ends its turn while Bee stops its process: it runs until the
-- turn of its attempt settled.
function M.racing(request: {[string]: unknown}): unknown
    local db = assert(sql.get("bee:db"))
    local rows, err = db:query("SELECT 1 FROM bee_session_turns WHERE phase = 'accepted' AND json_extract(checkpoint_json, '$.attempt_id') = ?", {request.attempt_id})
    db:release()
    if not rows then error(tostring(err)) end
    return #rows > 0 and M.running(request) or M.exited(request)
end
function M.racing_stop(request: {[string]: unknown}): unknown
    local db = assert(sql.get("bee:db"))
    local rows = assert(db:query("SELECT session_ref, workspace_id FROM bee_sessions WHERE json_extract(route_json, '$.native_attempt_id') = ?", {request.attempt_id}))
    db:release()
    local session = tostring(rows[1].session_ref)
    local hook = funcs.new():with_actor(assert(security.new_actor(session, {workspace_id = tostring(rows[1].workspace_id)})))
        :with_scope(security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))}))
    local raw, err = hook:call("bee.threads.sessions.binding:hook_boundary", {session = session, event = "Stop",
        operation_key = "race:" .. tostring(request.attempt_id), attempt_id = request.attempt_id, answer = "finished first"})
    if err then error(tostring(err)) end
    local reply = raw :: {ok: boolean, error: {message: string}?}
    if not reply.ok then error("the racing turn end was refused: " .. tostring(reply.error and reply.error.message)) end
    return M.exited(request)
end
return M
