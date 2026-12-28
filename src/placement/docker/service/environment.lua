-- SPDX-License-Identifier: MIT
local registry = require("registry")
local funcs = require("funcs")
local fs = require("fs")
local json = require("json")
local process = require("process")
local channel = require("channel")
local time = require("time")
local bounds = require("bounds")
local environment = require("environment")
local resources = require("resources")
local image = require("image")
local daemon = require("daemon")
local hash = require("hash")
local canonical = require("canonical")
local events = require("events")
local system = require("system")
local grants = require("grants")
local sql = require("sql")
local security = require("security")
local clock = require("clock")
local database = require("database")
local transaction = require("transaction")
local ask = require("ask")
local outcome = require("outcome")
local seam = require("seam")
local keep = require("keep")
local M = {}
type Channel = channel.Channel
type Object = {[string]: unknown}
local OPERATION = "prepare-environment:"
M.UNSTARTED = "the Docker gateway listener did not start"
M.UNSTOPPED = "the Docker gateway listener did not stop"
M.UNCONFIGURED = "the Docker gateway could not be configured"
M.UNREPORTED = "the approved Docker gateway did not report its address"
M.UNPROVISIONED = "Docker could not provision the gateway network"
M.UNRECORDED = "the Docker environment could not be recorded"
local function invoke(target: string, request: Object): (unknown, unknown) return funcs.call(target, request) end
local function configuration(): (Object?, string?)
    local entry = registry.get("bee.placement.docker.env:environment_configuration")
    local record = entry and bounds.object(entry.data)
    local data = record and bounds.object(record.value)
    if not data or bounds.fields(data, {"network", "endpoint", "listener", "readiness_policy", "approval_policy"})
        or not bounds.id(data.network) or not bounds.id(data.endpoint) or not bounds.id(data.listener) or not bounds.id(data.readiness_policy) or not bounds.id(data.approval_policy) then
        return nil, "the host selects no Docker network and gateway provisioning policy"
    end
    return data, nil
end
local function receipt(value: unknown): environment.Receipt?
    local data = bounds.object(value)
    if not data or bounds.fields(data, {"state", "selection_digest", "approval_id", "proposal_digest", "address", "grant_id"}) then return nil end
    local state = bounds.member(data.state, {"pending", "approved", "denied", "revoked"})
    local digest, id, proposal = bounds.line(data.selection_digest,64), bounds.id(data.approval_id), bounds.line(data.proposal_digest,64)
    local address = data.address == nil and nil or bounds.line(data.address,128)
    if not state then return nil end
    if not digest or #digest ~= 64 then return nil end
    if not id then return nil end
    if not proposal or #proposal ~= 64 then return nil end
    if data.address ~= nil and not address then return nil end
    if state == "approved" and not address then return nil end
    local result: environment.Receipt = {state = state, selection_digest = digest, approval_id = id, proposal_digest = proposal, address = address,grant_id = bounds.id(data.grant_id)}
    return result
end
-- admitted holds the person's standing consent for this exact environment on
-- this node, and counts the environment as its one use.
function M.admitted(recorded: environment.Receipt, selected: environment.Selection): string?
    local holder, node = security.actor(), system.node.id()
    if not holder or not node then return "Docker owner identity is unavailable" end
    local db, open_error = database.open()
    if not db then return open_error end
    local now = clock.milliseconds()
    local done = transaction.release(db, "Docker consent", transaction.write(db, "Docker consent", function(tx: sql.Transaction): transaction.Result
        local grant, read_error = grants.read(tx, recorded.approval_id .. ":grant")
        if not grant then return transaction.failure("DENIED", read_error or "Docker consent grant is unavailable") end
        if grant.domain ~= "docker_environment" or grant.owner_node ~= node or grant.metadata.selection_digest ~= selected.digest or grant.metadata.network ~= selected.network then
            return transaction.failure("DENIED", "Docker consent grant scope differs")
        end
        local refused = grants.allowed(tx, grant, holder:id(), grant.workspace_id, now)
        if refused then return transaction.failure("DENIED", refused) end
        local _, use_error = outcome.spend(tx, recorded.approval_id, grant.workspace_id, holder:id(), OPERATION .. selected.digest, now)
        return use_error and transaction.failure("DENIED", use_error) or transaction.success(true, false)
    end))
    return not done.ok and (done.message or "Docker consent no longer admits provisioning") or nil
end
-- standing reads the consent a recorded environment rests on.
local function standing(recorded: environment.Receipt): (grants.Grant?, string?)
    local db, open_error = database.open()
    if not db then return nil, open_error end
    local grant, read_error = grants.read(db, recorded.approval_id .. ":grant")
    db:release()
    return grant, read_error
end
function M.run(profile_ref: string, digest: string, network: string, workspace: string, recipient: string?, cancel: Channel<boolean>?, revoke: boolean?, wait_ms: integer?, requester_session: string?): (string?, string?)
    local config, config_error = configuration()
    if not config then return nil, config_error end
    if network ~= config.network then return nil, "Docker profile network is outside the host-selected provisioning policy" end
    local selected_json, encode_error = canonical.encode({profile_digest = digest, configuration = config},4096,8)
    local selected_digest = selected_json and hash.sha256(selected_json)
    if not selected_digest then return nil, encode_error or "Docker environment selection could not be measured" end
    digest = selected_digest
    local root = resources.root()
    local volume = root and fs.get(root)
    if not volume then return nil, "Docker environment receipt root unavailable" end
    local path = "/images/environment.json"
    local function load(): (environment.Receipt?, string?)
        local found = volume:stat(path)
        if not found then return nil, nil end
        local content = volume:readfile(path)
        if not content or #content > 4096 then return nil, "Docker environment receipt is unreadable" end
        local decoded = json.decode(content)
        local recorded = receipt(decoded)
        if not recorded then return nil, "Docker environment receipt is malformed" end
        return recorded, nil
    end
    local function save(value: environment.Receipt): string?
        local encoded = json.encode(value)
        local written, write_error = encoded and volume:writefile(path, encoded, {atomic = true})
        if not written then return keep.service(image.OWNER_SERVICE, "environment_record", M.UNRECORDED, write_error or "no write") end
        return nil
    end
    local function listener_action(kind: string, expected: string): string?
        local function unready(cause: unknown): string
            return keep.service(tostring(config.listener), "listener_" .. kind, kind == "start" and M.UNSTARTED or M.UNSTOPPED, cause)
        end
        local initial, initial_error = system.supervisor.state(tostring(config.listener))
        if kind == "stop" then
            if initial_error or not initial or (initial.status ~= "running" and initial.status ~= "starting" and initial.status ~= "stopping") then
                return nil
            end
        elseif not initial_error and initial and initial.status == expected then
            return nil
        end
        local updates, subscribe_error = events.subscribe("supervisor", "service.update")
        if not updates then return unready(subscribe_error or "supervisor updates are unavailable") end
        local sent, send_error = events.send("supervisor", "service." .. kind, tostring(config.listener))
        if not sent then
            updates:close()
            return unready(send_error or "gateway listener lifecycle request refused")
        end
        local deadline = time.timer("10s")
        local result: string? = nil
        while true do
            local current, read_error = system.supervisor.state(tostring(config.listener))
            if read_error or not current then result = unready(read_error or "gateway listener state unavailable"); break end
            if current.status == expected then break end
            if kind == "start" and current.status == "failed" then
                result = unready(current.details or "failed")
                break
            end
            local cases = {updates:channel():case_receive()}
            if deadline then cases[#cases + 1] = deadline:channel():case_receive() end
            if cancel then cases[#cases + 1] = cancel:case_receive() end
            local ev = channel.select(cases)
            if not ev.ok or (cancel and ev.channel == cancel) then
                result = "gateway listener state observation was interrupted"
                break
            end
            if deadline and ev.channel == deadline:channel() then
                result = "gateway listener did not reach " .. expected .. " (status: " .. tostring(current.status) .. ")"
                break
            end
        end
        if deadline then deadline:stop() end
        updates:close()
        return result
    end
    if revoke then
        local recorded, read_error = load()
        if not recorded then return nil, read_error or "Docker environment has no admission to revoke" end
        local grant, authority_error = standing(recorded)
        if not grant then return nil, authority_error or "Docker consent grant is unavailable" end
        local revoked, revoke_error = ask.call(invoke, "grant", {operation = "revoke", grant_id = grant.grant_id, expected_revision = grant.revision})
        if not revoked then return nil, revoke_error end
        listener_action("stop", "stopped")
        return "revoked",nil
    end
    local io: environment.IO = {
        load = load, save = save,
        progress = function(text)
            if recipient then process.send(recipient, image.TOPIC, {version = 1, detail = text, profile_ref = profile_ref}) end
        end,
        request = function(selected: environment.Selection): (environment.Approval?, string?)
            local req: Object = {workspace_id = selected.workspace, idempotency_key = "docker-environment:" .. selected.digest,
                request_kind = "permission", policy = selected.policy,
                proposal = {kind = "operation", ref = "bee.placement.docker.binding:prepare_environment", revision = selected.digest,
                    input_digest = selected.digest, payload = {network = selected.network, endpoint = config.endpoint, listener = config.listener, profile = selected.profile}},
                prompt = {text = "Allow Bee to create the " .. selected.network .. " Docker network and bind the restricted agent gateway to its host bridge? This network and gateway admission lasts until revoked from Your access in Needs you."}}
            if requester_session then req.origin = {session_id = requester_session} end
            local filed, error = ask.call(invoke, "request", req)
            local decoded = filed and receipt({state = "pending", selection_digest = selected.digest, approval_id = filed.approval_id,
                proposal_digest = filed.proposal_digest})
            if not decoded then return nil, error or "approval owner returned an invalid Docker environment approval" end
            local chosen: environment.Approval = {approval_id = decoded.approval_id, proposal_digest = decoded.proposal_digest}
            return chosen, nil
        end,
        await = function(approval: environment.Approval): (string?, string?)
            local changes, subscribe_error = ask.changes({cancel = cancel, within_ms = wait_ms})
            if not changes then return nil, subscribe_error end
            local view, problem = ask.await(invoke, changes, approval.approval_id)
            changes.close()
            if problem == ask.CANCELLED then return nil, "Docker environment approval wait was cancelled; no launch occurred" end
            if problem == ask.WAITING then return nil, "Docker environment approval " .. approval.approval_id .. " is waiting in Needs you; approve it there and retry" end
            if not view then return nil, problem end
            if view.proposal_digest ~= approval.proposal_digest then return nil, "Docker environment approval changed" end
            return bounds.line(view.decision, 32) or tostring(view.state), nil
        end,
        check = M.admitted,
        provision = function(selected: environment.Selection): (string?, string?)
            local stand_in = seam.call("bee.placement.docker.service.environment.provisioned")
            if stand_in ~= nil then return tostring(stand_in) end
            local function unprovisioned(cause: unknown): (string?, string?)
                return nil, keep.service(image.OWNER_SERVICE, "network_provision", M.UNPROVISIONED, cause)
            end
            local net, network_error = daemon.inspect("network", selected.network, cancel)
            if network_error then return unprovisioned(network_error) end
            if not net then
                local created, error = daemon.command({"docker", "--host", "unix:///var/run/docker.sock", "network", "create", "--driver", "bridge", "--label", "bee.owner=bee.placement.docker", selected.network}, nil, cancel)
                if not created then return unprovisioned(error) end
                net, network_error = daemon.inspect("network", selected.network, cancel)
                if network_error then return unprovisioned(network_error) end
            end
            local object = bounds.object(net)
            local labels = object and bounds.object(object.Labels)
            local ipam = object and bounds.object(object.IPAM)
            local configs = ipam and bounds.array(ipam.Config,8)
            local first = configs and bounds.object(configs[1])
            local gateway = first and bounds.line(first.Gateway,64)
            if not object or object.Driver ~= "bridge" or not labels or labels["bee.owner"] ~= "bee.placement.docker"
                or not gateway or not (gateway:match("^172%.") or gateway:match("^10%.") or gateway:match("^192%.168%.")) then
                return nil, "Docker network is not an owned private bridge; no gateway bridge_host admitted"
            end
            return gateway .. ":0", nil
        end,
        activate = function(recorded: environment.Receipt): string?
            if not recorded.address then return "Docker environment has no gateway address" end
            local overlay, error = registry.overlay("bee.placement.docker.env:environment")
            local function unconfigured(cause: unknown): string
                return keep.service(image.OWNER_SERVICE, "gateway_configure", M.UNCONFIGURED, cause)
            end
            if not overlay then return unconfigured(error) end
            local active = registry.get(tostring(config.endpoint))
            local active_data = active and bounds.object(active.data)
            local active_listener = registry.get(tostring(config.listener))
            local listener_data = active_listener and bounds.object(active_listener.data)
            local current_state = system.supervisor.state(tostring(config.listener))
            local running = current_state ~= nil and current_state.status == "running"
            if not running or not active_data or active_data.address ~= recorded.address or not listener_data or listener_data.addr ~= recorded.address then
                local endpoint = registry.get(tostring(config.endpoint))
                local listener = registry.get(tostring(config.listener))
                if not endpoint or not listener then return "host-selected gateway entries unavailable" end
                local stopped = listener_action("stop", "stopped")
                if stopped then return stopped end
                local changes = overlay:changes()
                changes:update({id = tostring(config.endpoint), kind = "registry.entry", meta = endpoint.meta, data = {address = recorded.address}})
                changes:update({id = tostring(config.listener), kind = "http.service", meta = listener.meta, data = {addr = recorded.address, lifecycle = {auto_start = true, stop_timeout = "2s"}}})
                local bridge_host = recorded.address:match("^([^:]+):")
                if not bridge_host then return "Docker gateway address is malformed" end
                changes:update({id = tostring(config.readiness_policy), kind = "security.policy.expr", data = {policy = {
                    actions = {"http_client.request", "http_client.private_ip"}, resources = "*", effect = "allow",
                    expression = '(action == "http_client.private_ip" && (resource == "127.0.0.1" || resource == "' .. bridge_host .. '")) || (action == "http_client.request" && (resource matches "^http://127[.]0[.]0[.]1:[0-9]+/ready$" || resource matches "^http://' .. bridge_host:gsub("%.", "[.]") .. ':[0-9]+/ready$"))'}}})
                local _, apply_error = changes:apply()
                if apply_error then return unconfigured(apply_error) end
                local started = listener_action("start", "running")
                if started then return started end
            end
            local updates, subscribe_error = events.subscribe("supervisor", "service.update")
            if not updates then return unconfigured(subscribe_error or "supervisor updates are unavailable") end
            local deadline = time.timer("10s")
            local result: string? = nil
            local last_err: string? = nil
            while true do
                local address, addr_err = funcs.call("bee.gateway.binding:address", {scope = "docker"})
                if addr_err then last_err = tostring(addr_err) end
                local chosen = bounds.object(address)
                if chosen and type(chosen.address) == "string" and chosen.address:match("^([^:]+):") == recorded.address:match("^([^:]+):") then break end
                local retry = time.after("100ms")
                local cases = {updates:channel():case_receive(), retry:case_receive()}
                if deadline then cases[#cases + 1] = deadline:channel():case_receive() end
                if cancel then cases[#cases + 1] = cancel:case_receive() end
                local ev = channel.select(cases)
                if not ev.ok or (cancel and ev.channel == cancel) then
                    result = "approved Docker gateway readiness observation was interrupted"
                    break
                end
                if deadline and ev.channel == deadline:channel() then
                    result = last_err and keep.service(tostring(config.listener), "gateway_address", M.UNREPORTED, last_err) or M.UNREPORTED
                    break
                end
            end
            if deadline then deadline:stop() end
            updates:close()
            return result
        end,
    }
    local selected: environment.Selection = {workspace = workspace, profile = profile_ref, digest = digest, network = network, policy = tostring(config.approval_policy)}
    local recorded, error = environment.prepare(io, selected)
    return recorded and recorded.address or nil, error
end
function M.recorded(): boolean
    local root = resources.root()
    local volume = root and fs.get(root)
    return volume ~= nil and volume:stat("/images/environment.json") ~= nil
end
function M.revoked(): boolean
    local root = resources.root()
    local volume = root and fs.get(root)
    local raw = volume and volume:readfile("/images/environment.json")
    local value = raw and json.decode(raw)
    local recorded = receipt(value)
    if not recorded then return false end
    local grant = standing(recorded)
    return grant ~= nil and grant.state == "revoked"
end
return M
