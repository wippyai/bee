-- MIT. Test-only carrier entry: the production run with a barrier that
-- stops the process after a named step, so recovery is proven from real
-- crash points. Excluded from packs.
local process = require("process")
local carrier = require("carrier_process")
local carrier_types = require("carrier_types")
local credential_protocol = require("credential_protocol")
local machine = require("machine")
local bounds = require("bounds")
local principals = require("principals")
local placement_types = require("placement_types")
local preferences_codec = require("preferences_codec")
local resolution = require("resolution")
local catalog = require("catalog")
local funcs = require("funcs")
local time = require("time")
local uuid = require("uuid")
local part_request = require("part_request")
local store = require("store")
local starting = require("starting")
-- crash_after ends the process at a step; pause_after holds it there until
-- the controller sends bee.carrier.continue, so a second carrier can act
-- in between. The controller hears bee.carrier.paused with the step name
-- once the process holds there. A comma-separated pause_after holds at each
-- named step in turn.
local function main(attempt_id: string, mode: string, controller: string?, crash_after: string?, batch: number?, pause_after: string?): {[string]: unknown}
    local chosen: "open" | "resume" = "open"
    if mode == "resume" then chosen = "resume" end
    if batch and batch >= 1 then machine.MAX_RECORDS_PER_COMMIT = math.floor(batch) end
    local continues = assert(process.listen("bee.carrier.continue", {message = true}))
    local pauses: {string} = {}
    for name in string.gmatch(pause_after or "", "[^,]+") do pauses[#pauses + 1] = name end
    local function after(step: string)
        if crash_after and step == crash_after then error("crash after " .. step) end
        if pauses[1] == step or pauses[1] == step .. "*" then
            if pauses[1] == step then table.remove(pauses, 1) end
            if controller then process.send(controller, "bee.carrier.paused", step) end
            continues:receive()
        end
    end
    return carrier.run(attempt_id, chosen, controller, after)
end
local function optional_text(value: unknown): string?
    if value == nil then return nil end
    assert(type(value) == "string", "fixture optional text")
    return value
end
type Request = carrier_types.Request
local function request(raw: unknown): Request
    local value = assert(bounds.object(raw))
    if value.choice ~= nil then return value :: Request end
    assert(type(value.thread_id) == "string" and type(value.action_id) == "string" and type(value.attempt_id) == "string")
    assert(type(value.owner_id) == "string")
    local owner_incarnation = assert(bounds.integer(value.owner_incarnation))
    assert(type(value.binding_ref) == "string" and type(value.profile_id) == "string" and type(value.brief) == "string" and type(value.policy_ref) == "string")
    local resources: {placement_types.ResourceGrant} = {}
    for index, item in ipairs(principals.objects(value.resources)) do
        assert(type(item.name) == "string" and type(item.root_ref) == "string" and type(item.subpath) == "string")
        local access: placement_types.Access
        if item.access == "read" then access = "read" elseif item.access == "write" then access = "write" else error("invalid fixture resource access") end
        local purpose: placement_types.Purpose
        if item.purpose == "project" then purpose = "project" elseif item.purpose == "session" then purpose = "session" elseif item.purpose == "cache" then purpose = "cache" elseif item.purpose == "output" then purpose = "output" else error("invalid fixture resource purpose") end
        resources[index] = {name = item.name, root_ref = item.root_ref, subpath = item.subpath, access = access, purpose = purpose}
    end
    local environment: {[string]: string} = {}
    for key, item in pairs(assert(bounds.object(value.environment))) do
        assert(type(item) == "string")
        environment[key] = item
    end
    local profile_grants: {placement_types.ProfileGrant}? = nil
    if value.profile_grants ~= nil then
        local grants: {placement_types.ProfileGrant} = {}
        for index, item in ipairs(principals.objects(value.profile_grants)) do
            assert(type(item.workspace_id) == "string" and type(item.name) == "string" and type(item.subpath) == "string")
            local access: placement_types.Access
            if item.access == "read" then access = "read" elseif item.access == "write" then access = "write" else error("invalid fixture grant access") end
            grants[index] = {workspace_id = item.workspace_id, name = item.name, subpath = item.subpath, access = access}
        end
        profile_grants = grants
    end
    local secrets: {credential_protocol.Secret} = {}
    for index, item in ipairs(bounds.array(value.secrets) or {}) do secrets[index] = assert(credential_protocol.secret(item)) end
    local preferences: placement_types.Preferences? = nil
    if value.preferences ~= nil then preferences = assert(preferences_codec.decode(value.preferences)) end
    local options: placement_types.WorkdirOptions? = nil
    if value.options ~= nil then options = assert(bounds.object(value.options)).worktree == "dedicated" and {worktree = "dedicated"} or {} end
    local origin_view: {view_id: string, instance_id: string}? = nil
    if value.origin_view ~= nil then
        local view = assert(bounds.object(value.origin_view))
        assert(type(view.view_id) == "string" and type(view.instance_id) == "string")
        origin_view = {view_id = view.view_id, instance_id = view.instance_id}
    end
    local resume: {attempt_id: string, conversation: string?, private_home: boolean}? = nil
    if value.resume ~= nil then
        local given = assert(bounds.object(value.resume))
        resume = {attempt_id = assert(bounds.id(given.attempt_id)), conversation = bounds.id(given.conversation), private_home = given.private_home == true}
    end
    local choice, fault = resolution.choose(assert(catalog.pin()), {binding_ref = value.binding_ref, profile_id = value.profile_id, policy_ref = value.policy_ref,
        placement_profile_ref = optional_text(value.placement_profile_ref), preferences = preferences})
    if not choice then error("plan: " .. tostring(fault and fault.message), 0) end
    return {title = "Fixture", request_key = value.attempt_id, thread_id = value.thread_id, action_id = value.action_id, attempt_id = value.attempt_id,
        owner_id = value.owner_id, owner_incarnation = owner_incarnation, choice = choice,
        brief = value.brief, resources = resources, environment = environment,
        profile_grants = profile_grants, secrets = secrets, options = options, origin_view = origin_view,
        session_ref = optional_text(value.session_ref), resume = resume, working_directory = optional_text(value.working_directory),
        workspace_id = optional_text(value.workspace_id), parent_action_id = optional_text(value.parent_action_id)}
end
-- attempt records what a case's request runs, once, under the client that will
-- carry it, and names the attempt; a refused request names why.
local function attempt(client: funcs.Executor, raw: {[string]: unknown}): (string?, string?)
    local reply, err = client:call("bee.tests.harness:record_attempt", raw)
    if err then return nil, tostring(err) end
    local answered = principals.reply(reply)
    if not answered.ok then return nil, tostring(answered.error and answered.error.message) end
    return tostring(raw.attempt_id), nil
end
local function io(): carrier_types.IO
    return {call = function(target: string, input: unknown): (unknown, string?)
            local reply, err = funcs.call(target, input)
            return reply, err and tostring(err) or nil
        end,
        send = function(target: string, topic: string, input: unknown) process.send(target, topic, input) end,
        self_pid = function(): string return tostring(process.pid()) end,
        now_ms = function(): integer return math.floor(time.now():unix_nano() / 1000000) end,
        key = function(): string return tostring(assert(uuid.v7())) end}
end
local function record(raw: {[string]: unknown}): {[string]: unknown}
    local db = assert(store.open())
    local row = store.row(db, assert(bounds.id(raw.attempt_id)))
    db:release()
    if row then return {ok = true, value = {}} end
    local ok, asked = pcall(request, raw)
    if not ok then return {ok = false, error = {code = "UNAVAILABLE", message = tostring(asked)}} end
    local refused = starting.record(io(), asked, assert(starting.digest(assert(part_request.decode_request(raw.start or {request_id = raw.attempt_id,
        definition_ref = "bee.test:definition", workspace_id = "workspace", brief = ""})))))
    if refused then return {ok = false, error = refused.error} end
    return {ok = true, value = {}}
end
return {main = main, request = request, attempt = attempt, record = record}
