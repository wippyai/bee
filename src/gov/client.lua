-- SPDX-License-Identifier: MIT
-- Typed client projection, request builders, and CDC change stream for the
-- Library app and Gateway installation flow.
local bounds = require("bounds")
local cdc = require("cdc")

local M = {}

M.CALL = "bee.gov:destination_call"
M.SHARE = "bee.gov:delivery_call"

type Object = {[string]: unknown}
type Fault = {code: string, message: string}
type Reply = {ok: true, error: nil, value: unknown} | {ok: false, error: Fault, value: nil}
type Phase = "waiting for you" | "installed" | "left out" | "removed"
type Available = {
    owner_id: string, component: string, version: string, source_workspace: string,
    digest: string, version_key: string, descriptor_digest: string,
    author: string?, title: string?,
}
type InstallItem = {
    workspace: string, slot: string, generation: integer, phase: Phase,
    wanted_digest: string?, approval_id: string?, applied_digest: string?,
    previous_digest: string?, previous_version: string?, title: string,
    version: string, source_node: string, component: string, maker: string,
    application: string?, problem: {code: string, target: string?, message: string, remedy: string}?,
    follow: boolean,
}
type ReviewLine = {text: string, heading: boolean, summary: string?}
type HubDiagnostic = {code: string, target: string, message: string, remedy: string}
type HubMigration = {id: string, database: string, ordinal: integer}
type HubReview = {
    workspace: string, slot: string, component: string, version: string,
    title: string, artifact_digest: string, ready: boolean,
    diagnostics: {HubDiagnostic}, migrations: {HubMigration},
    pending_migrations: integer, capabilities: {string}, applications: {string},
}
type State = {
    workspace_id: string, owner_node: string?,
    available: {Available}, installs: {InstallItem},
    selected_slot: string?, selected_available_key: string?,
    hub_review: HubReview?, hub_review_ready: boolean,
    technical: boolean, notice: string, fault: string,
}

function M.new(workspace_id: string): State
    return {
        workspace_id = workspace_id, owner_node = nil,
        available = {}, installs = {},
        selected_slot = nil, selected_available_key = nil,
        hub_review = nil, hub_review_ready = false,
        technical = false, notice = "", fault = "",
    }
end

function M.own_node(state: State): string? return state.owner_node end

function M.available_key(item: Available): string
    return item.owner_id .. "\0" .. item.source_workspace .. "\0" .. item.version .. "\0" .. item.digest
end

function M.reply(raw: unknown): Reply?
    local obj = bounds.object(raw)
    if not obj or type(obj.ok) ~= "boolean" then return nil end
    if obj.ok == true then return {ok = true, error = nil, value = obj.value} end
    local err = bounds.object(obj.error)
    local code = (err and bounds.id(err.code)) or bounds.id(obj.code) or "FAILED"
    local msg = (err and bounds.text(err.message, 4096)) or bounds.text(obj.message, 4096) or "operation failed"
    local fault: Fault = {code = code, message = msg}
    local bad: Reply = {ok = false, error = fault, value = nil}
    return bad
end

-- Request builders (no phases, no receipts, no plan slots, no leases).
function M.list_request(state: State): Object
    return {operation = "list", workspace_id = state.workspace_id}
end

function M.available_request(state: State): Object
    return {operation = "available", workspace_id = state.workspace_id}
end

function M.get_request(state: State, slot: string): Object
    return {operation = "get", workspace_id = state.workspace_id, slot = slot}
end

function M.install_request(state: State, item: Available, follow: boolean?): Object
    return {
        operation = "install", workspace_id = state.workspace_id, slot = item.source_workspace,
        source_owner = item.owner_id, version_key = item.version_key,
        descriptor_digest = item.descriptor_digest, follow = follow == true,
    }
end

function M.preview_hub_request(state: State, component: string, version: string, parameters: {Object}?, artifact_digest: string?): Object
    return {
        operation = "preview_hub", workspace_id = state.workspace_id,
        component = component, version = version, parameters = parameters or {},
        artifact_digest = artifact_digest,
    }
end

function M.install_hub_request(state: State, component: string, version: string, parameters: {Object}?, artifact_digest: string?): Object
    return {
        operation = "install_hub", workspace_id = state.workspace_id,
        component = component, version = version, parameters = parameters or {},
        artifact_digest = artifact_digest,
    }
end

function M.remove_request(state: State, slot: string, expected_generation: integer?): Object
    return {operation = "remove", workspace_id = state.workspace_id, slot = slot, expected_generation = expected_generation}
end

function M.back_request(state: State, slot: string, expected_generation: integer?): Object
    return {operation = "back", workspace_id = state.workspace_id, slot = slot, expected_generation = expected_generation}
end

function M.follow_request(state: State, slot: string, enabled: boolean, expected_generation: integer?): Object
    return {operation = "follow", workspace_id = state.workspace_id, slot = slot, enabled = enabled, expected_generation = expected_generation}
end

function M.share_request(state: State, slot: string, version: string): Object
    return {operation = "publish", workspace_id = state.workspace_id, source_overlay_id = slot, version = version}
end

-- Fold server replies into typed local state.
function M.apply_available(state: State, rep: Reply?): boolean
    if not rep then state.notice = "No answer from Library"; return false end
    if not rep.ok then state.notice = rep.error.message; state.fault = rep.error.code .. ": " .. rep.error.message; return false end
    local val = bounds.object(rep.value)
    if not val then state.notice = "Malformed available versions reply"; return false end
    if bounds.id(val.owner_node) then state.owner_node = bounds.id(val.owner_node) end
    local out: {Available} = {}
    for _, raw in ipairs(bounds.array(val.versions, 512) or {}) do
        local item = bounds.object(raw)
        local origin = item and bounds.object(item.origin) or nil
        if item and origin and bounds.id(origin.node) and bounds.id(origin.version) and bounds.digest_hex(item.digest) then
            local comp = tostring(origin.component or "")
            out[#out + 1] = {
                owner_id = tostring(origin.node), component = comp,
                version = tostring(origin.version), source_workspace = comp:gsub("^app%.", ""),
                digest = tostring(item.digest), version_key = tostring(item.version_key or ""),
                descriptor_digest = tostring(item.descriptor_digest or ""),
                author = type(origin.maker) == "string" and origin.maker ~= "" and (origin.maker :: string) or nil,
                title = type(item.title) == "string" and (item.title :: string) or nil,
            }
        end
    end
    state.available = out
    state.notice = ""
    return true
end

local function decode_install(raw: unknown): InstallItem?
    local item = bounds.object(raw)
    if not item or not bounds.id(item.workspace) or not bounds.id(item.slot) then return nil end
    local phase = item.phase
    if phase ~= "waiting for you" and phase ~= "installed" and phase ~= "left out" and phase ~= "removed" then return nil end
    local prob = bounds.object(item.problem)
    return {
        workspace = tostring(item.workspace), slot = tostring(item.slot),
        generation = math.floor(tonumber(item.generation) or 0), phase = phase :: Phase,
        wanted_digest = type(item.wanted_digest) == "string" and (item.wanted_digest :: string) or nil,
        approval_id = type(item.approval_id) == "string" and (item.approval_id :: string) or nil,
        applied_digest = type(item.applied_digest) == "string" and (item.applied_digest :: string) or nil,
        previous_digest = type(item.previous_digest) == "string" and (item.previous_digest :: string) or nil,
        previous_version = type(item.previous_version) == "string" and (item.previous_version :: string) or nil,
        title = tostring(item.title or item.slot), version = tostring(item.version or ""),
        source_node = tostring(item.source_node or ""), component = tostring(item.component or ""),
        maker = tostring(item.maker or ""),
        application = type(item.application) == "string" and (item.application :: string) or nil,
        problem = prob and {code = tostring(prob.code or ""), target = type(prob.target) == "string" and (prob.target :: string) or nil,
            message = tostring(prob.message or ""), remedy = tostring(prob.remedy or "")} or nil,
        follow = item.follow == true,
    }
end

function M.apply_list(state: State, rep: Reply?): boolean
    if not rep then state.notice = "No answer from Library"; return false end
    if not rep.ok then state.notice = rep.error.message; state.fault = rep.error.code .. ": " .. rep.error.message; return false end
    local val = bounds.object(rep.value)
    if not val then state.notice = "Malformed installs reply"; return false end
    if bounds.id(val.owner_node) then state.owner_node = bounds.id(val.owner_node) end
    local out: {InstallItem} = {}
    for _, raw in ipairs(bounds.array(val.installs, 256) or {}) do
        local dec = decode_install(raw)
        if dec then out[#out + 1] = dec end
    end
    state.installs = out
    state.notice = ""
    return true
end

function M.clear_hub_review(state: State)
    state.hub_review = nil
    state.hub_review_ready = false
end

function M.set_hub_review(state: State, rep: Reply?): boolean
    if not rep then
        M.clear_hub_review(state)
        state.notice = "No answer from Library"
        return false
    end
    if not rep.ok then
        M.clear_hub_review(state)
        state.fault = rep.error.code .. ": " .. rep.error.message
        state.notice = state.fault
        return false
    end
    local val = bounds.object(rep.value)
    local slot = val and bounds.id(val.slot) or nil
    local component = val and bounds.text(val.component, 160) or nil
    local version = val and bounds.id(val.version) or nil
    local digest = val and bounds.digest_hex(val.artifact_digest) or nil
    if not val or not slot or not component or component == "" or not version or not digest or type(val.ready) ~= "boolean" then
        M.clear_hub_review(state)
        state.notice = "Malformed Hub review reply"
        state.fault = state.notice
        return false
    end
    local diagnostics: {HubDiagnostic} = {}
    for _, raw in ipairs(bounds.array(val.diagnostics, 64) or {}) do
        local item = bounds.object(raw)
        if item then
            diagnostics[#diagnostics + 1] = {
                code = bounds.id(item.code) or "BLOCKED",
                target = bounds.text(item.target, 200) or slot,
                message = bounds.text(item.message, 2048) or "refused",
                remedy = bounds.text(item.remedy, 2048) or "",
            }
        end
    end
    local migrations: {HubMigration} = {}
    for _, raw in ipairs(bounds.array(val.migrations, 128) or {}) do
        local item = bounds.object(raw)
        if item and bounds.text(item.id, 200) and bounds.text(item.database, 160) then
            migrations[#migrations + 1] = {
                id = tostring(item.id), database = tostring(item.database),
                ordinal = bounds.integer(item.ordinal) or 0,
            }
        end
    end
    local capabilities: {string} = {}
    for _, raw in ipairs(bounds.array(val.capabilities, 64) or {}) do
        local text = bounds.text(raw, 512)
        if text and text ~= "" then capabilities[#capabilities + 1] = text end
    end
    local applications: {string} = {}
    for _, raw in ipairs(bounds.array(val.applications, 32) or {}) do
        local id = bounds.id(raw)
        if id then applications[#applications + 1] = id end
    end
    local pending = bounds.integer(val.pending_migrations)
    if not pending or pending < 0 then pending = #migrations end
    local ready = val.ready == true
    state.hub_review = {
        workspace = bounds.id(val.workspace) or state.workspace_id,
        slot = slot, component = component, version = version,
        title = bounds.text(val.title, 160) or component,
        artifact_digest = digest, ready = ready,
        diagnostics = diagnostics, migrations = migrations,
        pending_migrations = pending, capabilities = capabilities,
        applications = applications,
    }
    state.hub_review_ready = ready
    state.notice = ""
    if ready then
        state.fault = ""
    elseif #diagnostics > 0 then
        state.fault = diagnostics[1].code .. ": " .. diagnostics[1].message
    end
    return true
end

function M.review_rows(state: State): {ReviewLine}?
    local item = state.hub_review
    if not item then return nil end
    local rows: {ReviewLine} = {}
    local function put(text: string, heading: boolean, summary: string?)
        rows[#rows + 1] = {text = text, heading = heading, summary = summary}
    end
    put("Review", true, item.slot .. " · version " .. item.version)
    if item.ready then
        put("Verdict ready; the destination's preflight found nothing that blocks activation", false)
    else
        put("Verdict blocked; the destination's preflight refuses this plan", false)
    end
    put("Diagnostics", true, tostring(#item.diagnostics) .. " · pending migrations " .. tostring(item.pending_migrations))
    for _, diagnostic in ipairs(item.diagnostics) do
        put(diagnostic.code .. "  " .. diagnostic.target, false)
        put("    " .. diagnostic.message, false)
        if diagnostic.remedy ~= "" then put("    Next step: " .. diagnostic.remedy, false) end
    end
    for _, migration in ipairs(item.migrations) do
        put("PENDING_MIGRATION  " .. migration.id .. " on " .. migration.database, false)
    end
    if #item.diagnostics == 0 and item.pending_migrations == 0 then
        put("No diagnostics and no pending migrations", false)
    end
    if #item.capabilities > 0 then
        put("Capabilities", true, tostring(#item.capabilities))
        for _, line in ipairs(item.capabilities) do put("  " .. line, false) end
    end
    if state.technical then
        put("Changes", true)
        put("Artifact " .. item.artifact_digest, false)
    end
    return rows
end

function M.find_install(state: State, slot: string): InstallItem?
    for _, item in ipairs(state.installs) do if item.slot == slot then return item end end
    return nil
end

function M.phase_notice(item: InstallItem): string
    if item.phase == "waiting for you" then return "Approval waits in Needs you"
    elseif item.phase == "installed" then return item.title .. " " .. item.version .. " is installed"
    elseif item.phase == "left out" then return item.title .. " was left out: " .. (item.problem and item.problem.message or "refused")
    else return item.title .. " was removed" end
end

-- Subscribe to durable governance table changes via CDC (subscribe before reading initial state).
function M.watch(buffer: integer?): (any?, string?)
    local stream, err = cdc.stream("bee:changes", {tables = {"gov_install"}, ops = {"insert", "update", "delete"}, buffer = buffer or 64})
    if not stream then return nil, tostring(err) end
    return stream, nil
end

return M
