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

function M.prompt(workspace_id: string, profile_id: string, profile: protocol.Profile): string
    local lines = protocol.describe(profile)
    table.insert(lines, 1, 'Save new profile "' .. profile.name .. '" (' .. profile_id .. ', revision 0) in workspace ' .. workspace_id .. "?")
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
