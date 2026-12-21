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
local uuid = require("uuid")
local M = {}
type Channel = channel.Channel
type Object = {[string]: unknown}
local function approval_call(method: string, request: Object): (Object?, string?, string?, Object?)
    local reply, call_error = funcs.call("bee.approvals.binding:" .. method, request)
    local value = bounds.object(reply)
    local fault = value and bounds.object(value.error)
    if call_error or not value or value.ok ~= true then return nil, tostring(call_error or fault and fault.message or "approval owner did not answer"),fault and bounds.id(fault.code),value and bounds.object(value.value) end
    return bounds.object(value.value), nil
end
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
    if not data or bounds.fields(data, {"state", "selection_digest", "approval_id", "proposal_digest", "owner_incarnation", "address", "grant_id"}) then return nil end
    local state = bounds.member(data.state, {"pending", "approved", "denied", "revoked"})
    local digest, id, proposal = bounds.line(data.selection_digest,64), bounds.id(data.approval_id), bounds.line(data.proposal_digest,64)
    local incarnation = bounds.count(data.owner_incarnation)
    local address = data.address == nil and nil or bounds.line(data.address,128)
    if not state then return nil end
    if not digest or #digest ~= 64 then return nil end
    if not id then return nil end
    if not proposal or #proposal ~= 64 then return nil end
    if not incarnation or incarnation < 1 then return nil end
    if data.address ~= nil and not address then return nil end
    if state == "approved" and not address then return nil end
    local result: environment.Receipt = {state = state, selection_digest = digest, approval_id = id, proposal_digest = proposal, owner_incarnation = incarnation, address = address,grant_id = bounds.id(data.grant_id)}
    return result
end
-- The person's standing consent for this exact environment selection on this node.
function M.authority(recorded: environment.Receipt, selected: environment.Selection): (grants.Grant?,string?)
    local raw, err = approval_call("grant",{operation = "read",grant_id = recorded.approval_id .. ":grant"})
    local body = raw and bounds.object(raw.grant)
    if not body then return nil,err or "Docker consent grant is unavailable" end
    local grant, decode_error = grants.decode(body)
    if not grant then return nil,decode_error end
    local node, node_error = system.node.id()
    if not node then return nil,"node identity is unavailable: " .. tostring(node_error) end
    if grant.domain ~= "docker_environment" or grant.owner_node ~= node or grant.metadata.selection_digest ~= selected.digest or grant.metadata.network ~= selected.network then return nil,"Docker consent grant scope differs" end
    return grant,nil
end
-- Binds the person's approval of this exact environment selection to its one effect.
-- A decision made under an earlier approvals incarnation is revalidated under the
-- current one first; the caller has already matched it to this exact selection.
function M.consume(approval: environment.Approval, digest: string): string?
    local request: Object = {approval_id = approval.approval_id, proposal_digest = approval.proposal_digest,
        owner_incarnation = approval.owner_incarnation, effect_key = "docker-environment:" .. digest}
    local consumed, error, code, state = approval_call("consume", request)
    if not consumed and code == "REVALIDATE" then
        local current = state and bounds.integer(state.current_incarnation)
        if not current then return "Docker environment approval names no current authority" end
        local validated, validation_error = approval_call("revalidate", {approval_id = approval.approval_id,
            proposal_digest = approval.proposal_digest, owner_incarnation = current})
        if not validated then return validation_error or "Docker environment approval could not be revalidated" end
        request.owner_incarnation = current
        consumed, error = approval_call("consume", request)
    end
    if not consumed then return error or "Docker environment approval is not consumable" end
    return nil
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
        if not written then return tostring(write_error or "record Docker environment") end
        return nil
    end
    local function listener_action(kind: string, expected: string): string?
        local initial, initial_error = system.supervisor.state(tostring(config.listener))
        if kind == "stop" then
            if initial_error or not initial or (initial.status ~= "running" and initial.status ~= "starting" and initial.status ~= "stopping") then
                return nil
            end
        elseif not initial_error and initial and initial.status == expected then
            return nil
        end
        local updates, subscribe_error = events.subscribe("supervisor", "service.update")
        if not updates then return tostring(subscribe_error or "supervisor updates are unavailable") end
        local sent, send_error = events.send("supervisor", "service." .. kind, tostring(config.listener))
        if not sent then
            updates:close()
            return tostring(send_error or "gateway listener lifecycle request refused")
        end
        local deadline = time.timer("10s")
        local result: string? = nil
        while true do
            local current, read_error = system.supervisor.state(tostring(config.listener))
            if read_error or not current then result = tostring(read_error or "gateway listener state unavailable"); break end
            if current.status == expected then break end
            if kind == "start" and current.status == "failed" then
                result = "gateway listener failed to start: " .. tostring(current.details or "failed")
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
        local selected: environment.Selection = {workspace = workspace,profile = profile_ref,digest = digest,network = network,policy = tostring(config.approval_policy)}
        local grant, authority_error = M.authority(recorded,selected)
        if not grant then return nil,authority_error end
        local revoked, revoke_error = approval_call("grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = grant.revision})
        if not revoked then return nil,revoke_error end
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
                prompt = {text = "Allow Bee to create the " .. selected.network .. " Docker network and bind the restricted agent gateway to its host bridge? This network and gateway admission lasts until revoked from Needs you > Grants."}}
            if requester_session then req.origin = {session_id = requester_session} end
            local filed, error = approval_call("request", req)
            local decoded = filed and receipt({state = "pending", selection_digest = selected.digest, approval_id = filed.approval_id,
                proposal_digest = filed.proposal_digest, owner_incarnation = filed.owner_incarnation})
            if not decoded then return nil, error or "approval owner returned an invalid Docker environment approval" end
            local chosen: environment.Approval = {approval_id = decoded.approval_id, proposal_digest = decoded.proposal_digest, owner_incarnation = decoded.owner_incarnation}
            return chosen, nil
        end,
        await = function(approval: environment.Approval): (string?, string?)
            local announcements, subscribe_error = events.subscribe("bee.attention")
            if not announcements then return nil, tostring(subscribe_error or "approval announcements are unavailable") end
            local announced = announcements:channel()
            local deadline: time.Timer? = nil
            if wait_ms and wait_ms > 0 then
                local timer = time.timer(tostring(wait_ms) .. "ms")
                if timer then deadline = timer end
            end
            local decision: string? = nil
            local problem: string? = nil
            while true do
                local current, error = approval_call("read", {approval_id = approval.approval_id})
                if not current then problem = error; break end
                if current.proposal_digest ~= approval.proposal_digest then problem = "Docker environment approval changed"; break end
                if current.state ~= "pending" then decision = bounds.line(current.decision,32) or tostring(current.state); break end
                local cases = {announced:case_receive()}
                if cancel then cases[#cases + 1] = cancel:case_receive() end
                if deadline then cases[#cases + 1] = deadline:channel():case_receive() end
                local next_event = channel.select(cases)
                if not next_event.ok or next_event.channel == cancel then
                    problem = "Docker environment approval wait was cancelled; no launch occurred"
                    break
                end
                if deadline and next_event.channel == deadline:channel() then
                    problem = "Docker environment approval " .. approval.approval_id .. " is waiting in Needs you; approve it there and retry"
                    break
                end
            end
            if deadline then deadline:stop() end
            announcements:close()
            return decision, problem
        end,
        check = function(recorded: environment.Receipt,selected: environment.Selection): string?
            local grant, err = M.authority(recorded,selected)
            if not grant then return err or "Docker consent grant is unavailable" end
            local effect = assert(uuid.v7())
            local reserved, reserve_error = approval_call("grant",{operation = "reserve",grant_id = grant.grant_id,subject = grant.subject,scope = grant.scope,effect_key = effect,expected_revision = grant.revision})
            if not reserved then return reserve_error or "Docker consent could not reserve admission" end
            local admitted, admission_error = approval_call("grant",{operation = "admit",grant_id = grant.grant_id,subject = grant.subject,scope = grant.scope,effect_key = effect,expected_revision = reserved.revision})
            if not admitted then return admission_error or "Docker consent no longer admits provisioning" end
            return nil
        end,
        consume = function(approval: environment.Approval): string? return M.consume(approval, digest) end,
        provision = function(selected: environment.Selection): (string?, string?)
            local net, network_error = daemon.inspect("network", selected.network, cancel)
            if network_error then return nil, network_error end
            if not net then
                local created, error = daemon.command({"docker", "--host", "unix:///var/run/docker.sock", "network", "create", "--driver", "bridge", "--label", "bee.owner=bee.placement.docker", selected.network}, nil, cancel)
                if not created then return nil, error end
                net, network_error = daemon.inspect("network", selected.network, cancel)
                if network_error then return nil, network_error end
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
            if not overlay then return tostring(error) end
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
                if apply_error then return tostring(apply_error) end
                local started = listener_action("start", "running")
                if started then return started end
            end
            local updates, subscribe_error = events.subscribe("supervisor", "service.update")
            if not updates then return tostring(subscribe_error or "supervisor updates are unavailable") end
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
                    result = "approved Docker gateway did not report its address" .. (last_err and (": " .. last_err) or "")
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
    local current = approval_call("grant",{operation = "read",grant_id = recorded.approval_id .. ":grant"})
    local grant = current and bounds.object(current.grant)
    return grant ~= nil and grant.state == "revoked"
end
return M
