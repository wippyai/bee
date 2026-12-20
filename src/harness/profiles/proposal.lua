-- SPDX-License-Identifier: MIT
-- Typed canonical proposal record for a new saved agent profile proposed over
-- MCP and reviewed in Needs you before save.
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local protocol = require("protocol")
local M = {}
M.REF = "bee.harness.profiles:propose"
M.REVISION = "1"
type Object = {[string]: unknown}
type BindingRef = {binding_id: string, credential_generation: integer, subject: string, action_id: string, attempt_id: string, thread_id: string}
type Draft = {workspace_id: string, profile_id: string, expected_revision: integer, idempotency_key: string,
    profile: protocol.Profile, draft_digest: string, storage_digest: string}
type Expected = {profile_id: string, expected_revision: integer, idempotency_key: string, profile: protocol.Profile, storage_digest: string?}

function M.effect_key(approval_id: string): string
    return "profile-save:" .. approval_id
end

function M.request_key(binding_id: string, idempotency_key: string): (string?, string?)
    local sum, err = hash.sha256(binding_id .. ":" .. idempotency_key)
    if not sum or err then return nil, tostring(err or "hash profile proposal key") end
    return "profile-propose:" .. sum, nil
end

function M.digest(value: unknown): (string?, string?)
    local encoded, encode_error = canonical.encode(value)
    if not encoded then return nil, tostring(encode_error or "encode canonical profile") end
    local sum, hash_error = hash.sha256(encoded)
    if not sum or hash_error then return nil, tostring(hash_error or "digest canonical profile") end
    return sum, nil
end

local function sorted_keys(map: {[string]: unknown}): {string}
    local keys: {string} = {}
    for key in pairs(map) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end

local function join_list(items: {string}?): string
    if not items or #items == 0 then return "none" end
    return table.concat(items, ", ")
end

local function summarize_context(context: protocol.Context?): string
    if not context or next(context) == nil then return "none" end
    local parts: {string} = {}
    for _, key in ipairs(sorted_keys(context)) do
        parts[#parts + 1] = key .. "=" .. tostring(context[key])
    end
    return table.concat(parts, ", ")
end

local function summarize_provider(provider: protocol.Provider): {string}
    local lines: {string} = {"Model: " .. (provider.model or "default")}
    if provider.effort then lines[#lines + 1] = "Effort: " .. provider.effort end
    if provider.permission_mode then lines[#lines + 1] = "Permission mode: " .. provider.permission_mode end
    if provider.tool_allow and #provider.tool_allow > 0 then lines[#lines + 1] = "Provider allow: " .. join_list(provider.tool_allow) end
    if provider.tool_deny and #provider.tool_deny > 0 then lines[#lines + 1] = "Provider deny: " .. join_list(provider.tool_deny) end
    if provider.options and next(provider.options) ~= nil then
        local encoded = canonical.encode(provider.options) or "{}"
        lines[#lines + 1] = "Provider options: " .. encoded
    end
    if provider.env and next(provider.env) ~= nil then
        local refs: {string} = {}
        for _, name in ipairs(sorted_keys(provider.env)) do
            local entry = provider.env[name]
            if entry and entry.kind == "credential" then refs[#refs + 1] = name .. "=credential:" .. entry.credential_ref end
        end
        lines[#lines + 1] = "Environment credentials: " .. join_list(refs)
    end
    if provider.system_prompt_append and provider.system_prompt_append ~= "" then
        lines[#lines + 1] = "Instructions: " .. provider.system_prompt_append:gsub("%c", " "):sub(1, 240)
    end
    return lines
end

local function summarize_folders(profile: protocol.Profile): {string}
    local lines: {string} = {}
    if profile.workdir then
        local path = profile.workdir.path == "" and "." or profile.workdir.path
        lines[#lines + 1] = "Working folder: " .. profile.workdir.root_ref .. ":" .. path
    else
        lines[#lines + 1] = "Working folder: workspace default"
    end
    if profile.placement then
        if profile.placement.kind == "native" then
            lines[#lines + 1] = "Placement: native (" .. profile.placement.home .. " home)"
        else
            local text = "Placement: docker (" .. profile.placement.profile_ref .. ")"
            if profile.placement.overrides and next(profile.placement.overrides) ~= nil then
                text = text .. " overrides " .. (canonical.encode(profile.placement.overrides) or "{}")
            end
            lines[#lines + 1] = text
        end
    else
        lines[#lines + 1] = "Placement: default"
    end
    local files = profile.bee.files or {}
    if #files == 0 then
        lines[#lines + 1] = "Folder grants: none"
    else
        local entries: {string} = {}
        for _, file in ipairs(files) do
            local subpath = file.subpath == "" and "." or file.subpath
            entries[#entries + 1] = file.access .. " " .. file.workspace_id .. "/" .. file.resource .. ":" .. subpath
        end
        lines[#lines + 1] = "Folder grants: " .. table.concat(entries, "; ")
    end
    return lines
end

local function summarize_privileges(profile: protocol.Profile): {string}
    local mcp_items = profile.bee.mcp or {}
    local mcp_parts: {string} = {}
    for _, item in ipairs(mcp_items) do
        local scope = next(item.scope) ~= nil and (" " .. (canonical.encode(item.scope) or "{}")) or ""
        mcp_parts[#mcp_parts + 1] = item.tool .. scope
    end
    local ws_parts: {string} = {}
    for _, ws in ipairs(profile.bee.workspaces or {}) do
        ws_parts[#ws_parts + 1] = ws.workspace_id .. " (" .. table.concat(ws.operations, ", ") .. ")"
    end
    local lines: {string} = {
        "MCP tools: " .. (#mcp_parts > 0 and table.concat(mcp_parts, "; ") or "none"),
        "Workspace access: " .. (#ws_parts > 0 and table.concat(ws_parts, "; ") or "current workspace only"),
        "Permission answers: " .. (profile.bee.permission_answers or "default"),
        "Active traits: " .. join_list(profile.active_traits),
        "Requestable traits: " .. join_list(profile.requestable),
    }
    if profile.bee.credential_refs and #profile.bee.credential_refs > 0 then
        lines[#lines + 1] = "Credential refs: " .. join_list(profile.bee.credential_refs)
    end
    if profile.bee.approval_leases and #profile.bee.approval_leases > 0 then
        lines[#lines + 1] = "Approval leases: " .. join_list(profile.bee.approval_leases)
    end
    return lines
end

function M.prompt(workspace_id: string, profile_id: string, profile: protocol.Profile): string
    local lines: {string} = {
        'Save new profile "' .. profile.name .. '" (' .. profile_id .. ', revision 0) in workspace ' .. workspace_id .. "?",
        "Definition: " .. profile.definition_ref .. " · Driver: " .. profile.driver_binding_ref,
    }
    for _, line in ipairs(summarize_provider(profile.provider)) do lines[#lines + 1] = line end
    lines[#lines + 1] = "Role: " .. (profile.role or "none")
    lines[#lines + 1] = "Context: " .. summarize_context(profile.context)
    for _, line in ipairs(summarize_folders(profile)) do lines[#lines + 1] = line end
    for _, line in ipairs(summarize_privileges(profile)) do lines[#lines + 1] = line end
    local text = table.concat(lines, "\n")
    if #text > 16000 then text = text:sub(1, 16000) end
    return text
end

function M.build(binding: BindingRef, draft: Draft, requester_name: string?): (Object, Object, string)
    local payload: Object = {
        binding_id = binding.binding_id,
        credential_generation = binding.credential_generation,
        subject = binding.subject,
        action_id = binding.action_id,
        attempt_id = binding.attempt_id,
        thread_id = binding.thread_id,
        workspace_id = draft.workspace_id,
        profile_id = draft.profile_id,
        expected_revision = draft.expected_revision,
        idempotency_key = draft.idempotency_key,
        draft_digest = draft.draft_digest,
        storage_digest = draft.storage_digest,
        profile = draft.profile,
    }
    if requester_name and requester_name ~= "" then payload.requester_name = requester_name end
    local proposal: Object = {kind = "operation", ref = M.REF, revision = M.REVISION, payload = payload}
    local scope: Object = {
        binding_id = binding.binding_id,
        credential_generation = binding.credential_generation,
        workspace_id = draft.workspace_id,
        profile_id = draft.profile_id,
        expected_revision = draft.expected_revision,
        idempotency_key = draft.idempotency_key,
        draft_digest = draft.draft_digest,
        storage_digest = draft.storage_digest,
    }
    return proposal, scope, M.prompt(draft.workspace_id, draft.profile_id, draft.profile)
end

function M.verify(proposal_raw: unknown, binding: BindingRef, workspace_id: string, expected: Expected?): (Object?, string?)
    local proposal = bounds.object(proposal_raw)
    if not proposal or proposal.kind ~= "operation" or proposal.ref ~= M.REF or proposal.revision ~= M.REVISION then
        return nil, "approval is not a saved profile proposal"
    end
    local payload = bounds.object(proposal.payload)
    if not payload then return nil, "profile proposal payload is missing" end
    if payload.binding_id ~= binding.binding_id or payload.subject ~= binding.subject
        or payload.action_id ~= binding.action_id or payload.attempt_id ~= binding.attempt_id
        or payload.thread_id ~= binding.thread_id or payload.workspace_id ~= workspace_id then
        return nil, "profile proposal belongs to another binding, subject or workspace"
    end
    if bounds.count(payload.credential_generation) ~= binding.credential_generation then
        return nil, "profile proposal belongs to a stale credential generation"
    end
    if bounds.count(payload.expected_revision) ~= 0 then
        return nil, "profile proposal does not target a new saved profile"
    end
    local profile_id = bounds.id(payload.profile_id)
    local idempotency_key = bounds.id(payload.idempotency_key)
    local draft_digest = bounds.digest_hex(payload.draft_digest)
    local storage_digest = bounds.digest_hex(payload.storage_digest)
    if not profile_id or not idempotency_key or not draft_digest or not storage_digest then
        return nil, "profile proposal identity is malformed"
    end
    local decoded, decode_error = protocol.profile(payload.profile)
    if not decoded then return nil, decode_error or "profile proposal draft is invalid" end
    local env_error = protocol.no_literal_env(decoded)
    if env_error then return nil, env_error end
    local measured, digest_error = M.digest(decoded)
    if not measured or measured ~= draft_digest then
        return nil, digest_error or "profile proposal draft digest differs"
    end
    if expected then
        if expected.expected_revision ~= 0 then return nil, "approved profile proposal only creates a new saved profile" end
        if expected.profile_id ~= profile_id then return nil, "approved profile_id differs from request" end
        if expected.idempotency_key ~= idempotency_key then return nil, "approved idempotency_key differs from request" end
        local requested_digest, requested_error = M.digest(expected.profile)
        if not requested_digest or requested_digest ~= draft_digest
            or canonical.encode(expected.profile) ~= canonical.encode(decoded) then
            return nil, requested_error or "requested profile differs from the approved proposal"
        end
        if expected.storage_digest and expected.storage_digest ~= storage_digest then
            return nil, "requested profile options differ from the approved proposal"
        end
    end
    return payload, nil
end

return M
