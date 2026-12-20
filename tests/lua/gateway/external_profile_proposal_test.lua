-- MIT. End-to-end MCP profile proposal flow for a paired external client:
-- exact Needs you review, before-approval denial, wrong-scope denial, replay,
-- revocation, expiry, secret rejection, and stale credential generation.
local test = require("test")
local approval_effect = require("approval_effect")
local external = require("external")
local gateway = require("gateway")
local review_lines = require("review_lines")
local funcs = require("funcs")
local security = require("security")
local json = require("json")
local sql = require("sql")
local uuid = require("uuid")
local bounds = require("bounds")
local http_client = require("http_client")
local WORKSPACE = "mcp-external-profile-proposal"
local OTHER_WORKSPACE = "mcp-external-profile-other"
type Object = {[string]: unknown}
type Client = {id: string, workspace: string, endpoint: string, action: string, token: string, pairing_approval: string, binding_id: string}

local function fresh(): string
    return assert(uuid.v7())
end

local function value(reply: unknown): Object
    local object = assert(bounds.object(reply))
    if object.ok ~= true then error(json.encode(object) or "invalid reply") end
    return assert(bounds.object(object.value))
end

local function inbox_actor(workspace: string): funcs.Executor
    return funcs.new():with_actor(security.new_actor("bee.application:" .. workspace .. ":needs-you",
        {workspace_id = workspace, definition_id = "bee.approvals.inbox.app:app"}))
end

local function decide(workspace: string, approval_id: unknown, decision: string): Object
    return approval_effect.decide(inbox_actor(workspace), approval_id, decision)
end

local function read_approval(workspace: string, approval_id: unknown): Object
    local raw, err = inbox_actor(workspace):call("bee.approvals.binding:read", {approval_id = approval_id})
    assert(not err, tostring(err))
    return value(raw)
end

local function rpc(endpoint: string, action: string, token: string, method: string, params: Object): Object
    local response, err = http_client.post("http://" .. endpoint .. "/mcp/" .. action, {
        headers = {["Content-Type"] = "application/json", Authorization = "Bearer " .. token},
        body = assert(json.encode({jsonrpc = "2.0", id = 1, method = method, params = params})),
        timeout = 30,
    })
    if not response or err then error("MCP HTTP call fails: " .. tostring(err)) end
    return assert(bounds.object(json.decode(tostring(response.body))))
end

local function tool_call(client: Client, name: string, arguments: Object): Object
    local reply = rpc(client.endpoint, client.action, client.token, "tools/call", {name = name, arguments = arguments})
    local result = bounds.object(reply.result)
    if not result then return {rpc_error = reply.error} end
    return assert(bounds.object(result.structuredContent))
end

local function pair_client(name: string, workspace: string, traits: {string}): (Client, string?)
    local caller = "fixture-" .. fresh()
    local paired = value(external.request({name = name, workspace_id = workspace, caller = caller}))
    decide(workspace, paired.approval_id, "approved")
    local id = assert(bounds.id(paired.client_id))
    local issued = value(external.complete(id, caller))
    local list = value(external.list(workspace))
    local binding_id: string? = nil
    for _, raw in ipairs(assert(bounds.array(list.clients, 128))) do
        local row = assert(bounds.object(raw))
        if row.client_id == id then binding_id = assert(bounds.id(row.binding_id)) end
    end
    local client: Client = {
        id = id, workspace = workspace, endpoint = assert(bounds.text(issued.endpoint, 256)),
        action = assert(bounds.id(issued.action_id)), token = assert(bounds.text(issued.token, 128)),
        pairing_approval = assert(bounds.id(paired.approval_id)), binding_id = assert(binding_id),
    }
    local last_trait_approval: string? = nil
    for _, trait in ipairs(traits) do
        local asked = tool_call(client, "session", {operation = "request_access",
            idempotency_key = "grant-" .. trait:gsub("[^%w]", "-") .. "-" .. fresh(),
            traits = {trait}, reason = "Grant " .. trait})
        test.eq(asked.ok, true, tostring(json.encode(asked)))
        local approval = assert(bounds.object(asked.value))
        decide(workspace, approval.approval_id, "approved")
        last_trait_approval = assert(bounds.id(approval.approval_id))
    end
    return client, last_trait_approval
end

local function agy_profile(name: string, overrides: Object?): Object
    local profile: Object = {
        schema_revision = "bee.agent-profile@3",
        name = name,
        definition_ref = "bee.driver.agy.profiles:default_window",
        driver_binding_ref = "bee.drivers.agy.binding:binding",
        provider = {model = "gemini-helium"},
        role = "Review backend changes",
        context = {project = "bee", strict = true},
        workdir = {root_ref = "project", path = "src"},
        placement = {kind = "native", home = "private"},
        bee = {
            mcp = {},
            permission_answers = "ask",
            files = {{workspace_id = WORKSPACE, resource = "project", subpath = "src", access = "read"}},
        },
    }
    for key, item in pairs(overrides or {}) do profile[key] = item end
    return profile
end

local function card_text(view: Object): string
    local card = assert(review_lines.card(view, {}))
    local parts: {string} = {card.title, card.maker or "", card.scope}
    for _, section in ipairs(card.sections) do
        parts[#parts + 1] = section.heading
        for _, line in ipairs(section.lines) do parts[#parts + 1] = line end
    end
    return table.concat(parts, "\n")
end

local function define_tests()
    value(gateway.open({address = assert(gateway.endpoint())}))
    test.describe("External MCP saved profile proposals", function()
        test.it("requires exact Needs you approval before saving, enforces wrong scope and replay, and grants person consent", function()
            local client, profiles_trait_approval = pair_client("Paired E2E", WORKSPACE,
                {"bee.node:workspace", "bee.mcp:sessions", "bee.mcp:profiles"})
            local peer = pair_client("Peer client", WORKSPACE, {"bee.mcp:profiles"})
            local foreign = pair_client("Foreign client", OTHER_WORKSPACE, {"bee.mcp:profiles"})
            local profile_id = "agy-helium-" .. fresh()
            local key = "propose-" .. fresh()
            local draft = agy_profile("Agy Helium " .. fresh())

            -- Direct profile put without approval stays denied and suggests propose.
            local unapproved = tool_call(client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft})
            test.eq(unapproved.ok, false)
            local unapproved_err = assert(bounds.object(unapproved.error))
            test.eq(unapproved_err.code, "DENIED")
            test.is_true(tostring(unapproved_err.message):find("grant does not approve profile choices", 1, true) ~= nil, tostring(json.encode(unapproved)))
            test.is_true(tostring(unapproved_err.remedy):find("propose", 1, true) ~= nil, tostring(json.encode(unapproved)))

            -- Pairing or bee.mcp:profiles trait approval can never stand in for a profile proposal.
            for _, wrong_approval in ipairs({client.pairing_approval, assert(profiles_trait_approval)}) do
                local forged = tool_call(client, "profile", {operation = "put", profile_id = profile_id,
                    expected_revision = 0, idempotency_key = key, profile = draft, approval_id = wrong_approval})
                test.eq(forged.ok, false)
                test.eq(assert(bounds.object(forged.error)).code, "DENIED")
            end

            -- Propose the exact new saved profile.
            local proposed = tool_call(client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft})
            test.eq(proposed.ok, true, tostring(json.encode(proposed)))
            local proposal_val = assert(bounds.object(proposed.value))
            local approval_id = assert(bounds.id(proposal_val.approval_id))
            test.eq(proposal_val.status, "pending")
            test.eq(proposal_val.profile_id, profile_id)
            test.eq(proposal_val.expected_revision, 0)

            -- Needs you displays exact profile, provider/model, role, context, folder access and privileges BEFORE save.
            local view = read_approval(WORKSPACE, approval_id)
            local rendered = card_text(view)
            for _, expected in ipairs({
                tostring(draft.name), profile_id, "revision 0",
                "bee.driver.agy.profiles:default_window", "bee.drivers.agy.binding:binding", "gemini-helium",
                "Review backend changes", "project=bee", "strict=true",
                "project:src", "native (private home)", "read " .. WORKSPACE .. "/project:src",
                "MCP tools: none", "Permission answers: ask", "Active traits: none", "Requestable traits: none",
            }) do
                test.is_true(rendered:find(expected, 1, true) ~= nil, "missing in card: " .. expected .. "\n" .. rendered)
            end

            -- Approval windows are refused on profile proposals (one exact save only).
            local window_attempt = assert(bounds.object((inbox_actor(WORKSPACE):call("bee.approvals.binding:decide", {
                approval_id = approval_id, expected_revision = view.revision, decision = "approved",
                proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest, window_ttl_ms = 1800000,
            }))))
            test.eq(window_attempt.ok, false)

            -- Before-approval put is denied and nothing is saved.
            local before = tool_call(client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft, approval_id = approval_id})
            test.eq(before.ok, false)
            test.eq(assert(bounds.object(before.error)).code, "DENIED")
            local missing = tool_call(client, "profile", {operation = "get", profile_id = profile_id})
            test.eq(missing.ok, false)
            test.eq(assert(bounds.object(missing.error)).code, "NOT_FOUND")

            -- Changed retry with same idempotency_key conflicts; identical retry replays.
            local changed_draft = agy_profile(tostring(draft.name), {provider = {model = "gemini-carbon"}})
            local conflict = tool_call(client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = changed_draft})
            test.eq(conflict.ok, false)
            test.eq(assert(bounds.object(conflict.error)).code, "CONFLICT")
            local replayed_prop = tool_call(client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft})
            test.eq(replayed_prop.ok, true, "replayed_prop: " .. tostring(json.encode(replayed_prop)))
            test.eq(assert(bounds.object(replayed_prop.value)).approval_id, approval_id)

            -- Person approves the exact proposal in Needs you.
            decide(WORKSPACE, approval_id, "approved")
            local polled = tool_call(client, "profile", {operation = "status", approval_id = approval_id})
            test.eq(polled.ok, true, "polled: " .. tostring(json.encode(polled)))
            test.eq(assert(bounds.object(polled.value)).status, "approved")

            -- Wrong scope attempts after approval must fail WITHOUT consuming the approval.
            local wrong_cases: {{client: Client, args: Object}} = {
                {client = client, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = agy_profile(tostring(draft.name), {provider = {model = "gemini-carbon"}})}},
                {client = client, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = agy_profile(tostring(draft.name), {role = "Admin"})}},
                {client = client, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = agy_profile(tostring(draft.name), {context = {project = "other"}})}},
                {client = client, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = agy_profile(tostring(draft.name), {bee = {mcp = {{tool = "docs", scope = {}}}}})}},
                {client = client, args = {operation = "put", profile_id = "other-" .. fresh(), expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = draft}},
                {client = client, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = "other-" .. fresh(), approval_id = approval_id, profile = draft}},
                {client = client, args = {operation = "put", profile_id = profile_id, expected_revision = 1, idempotency_key = key, approval_id = approval_id, profile = draft}},
                {client = peer, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = draft}},
                {client = foreign, args = {operation = "put", profile_id = profile_id, expected_revision = 0, idempotency_key = key, approval_id = approval_id, profile = draft}},
            }
            for index, case in ipairs(wrong_cases) do
                local refused = tool_call(case.client, "profile", case.args)
                test.eq(refused.ok, false, "wrong scope case " .. tostring(index) .. " should fail")
            end

            -- Exact approved profile save succeeds over real MCP!
            local saved = tool_call(client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft, approval_id = approval_id})
            test.eq(saved.ok, true, tostring(json.encode(saved)))
            local saved_val = assert(bounds.object(saved.value))
            test.eq(saved_val.profile_id, profile_id)
            test.eq(saved_val.revision, 1)
            test.eq(saved_val.grant_state, "active")
            local grant_id = assert(bounds.id(saved_val.grant_id))

            -- Persisted profile and person-consent profile_choices grant are exact.
            local got = tool_call(client, "profile", {operation = "get", profile_id = profile_id})
            test.eq(got.ok, true, "got: " .. tostring(json.encode(got)))
            local loaded = assert(bounds.object(assert(bounds.object(got.value)).profile))
            test.eq(assert(bounds.object(loaded.provider)).model, "gemini-helium")
            test.eq(loaded.role, "Review backend changes")
            local grant_reply = value(inbox_actor(WORKSPACE):call("bee.approvals.binding:grant", {operation = "read", grant_id = grant_id}))
            local grant = assert(bounds.object(grant_reply.grant))
            test.eq(grant.domain, "profile_choices")
            test.eq(grant.approval_id, approval_id)
            test.eq(grant.granted_definition, "bee.approvals.inbox.app:app")
            test.eq(assert(bounds.object(grant.provenance)).kind, "consent")

            -- Identical replay succeeds idempotently; reusing approval for another profile fails.
            local replayed_save = tool_call(client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft, approval_id = approval_id})
            test.eq(replayed_save.ok, true, "replayed_save: " .. tostring(json.encode(replayed_save)))
            test.eq(assert(bounds.object(replayed_save.value)).revision, 1)
            test.eq(assert(bounds.object(replayed_save.value)).grant_id, grant_id)

            -- External client still cannot save another profile without a new approval.
            local second_unapproved = tool_call(client, "profile", {operation = "put", profile_id = "second-" .. fresh(),
                expected_revision = 0, idempotency_key = fresh(), profile = agy_profile("Second " .. fresh())})
            test.eq(second_unapproved.ok, false)
            test.eq(assert(bounds.object(second_unapproved.error)).code, "DENIED")

            -- Re-proposing an existing profile_id or taken name is refused before Needs you.
            local existing_prop = tool_call(client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = fresh(), profile = agy_profile("Renamed " .. fresh())})
            test.eq(existing_prop.ok, false)
            test.eq(assert(bounds.object(existing_prop.error)).code, "CONFLICT")
            local duplicate_name = tool_call(client, "profile", {operation = "propose", profile_id = "dup-" .. fresh(),
                expected_revision = 0, idempotency_key = fresh(), profile = draft})
            test.eq(duplicate_name.ok, false)
            test.eq(assert(bounds.object(duplicate_name.error)).code, "INVALID_ARGUMENT")

            -- A profile requesting explicit MCP tools and traits shows them in Needs you and saves after approval.
            local priv_id, priv_key = "priv-" .. fresh(), fresh()
            local priv_draft = agy_profile("Privileged " .. fresh(), {
                active_traits = {"bee.node:workspace"},
                bee = {mcp = {{tool = "workspace", scope = {}}}, permission_answers = "ask"},
            })
            local priv_prop = tool_call(client, "profile", {operation = "propose", profile_id = priv_id,
                expected_revision = 0, idempotency_key = priv_key, profile = priv_draft})
            test.eq(priv_prop.ok, true, tostring(json.encode(priv_prop)))
            local priv_approval = assert(bounds.id(assert(bounds.object(priv_prop.value)).approval_id))
            local priv_card = card_text(read_approval(WORKSPACE, priv_approval))
            test.is_true(priv_card:find("MCP tools: workspace", 1, true) ~= nil, priv_card)
            test.is_true(priv_card:find("Active traits: bee.node:workspace", 1, true) ~= nil, priv_card)
            decide(WORKSPACE, priv_approval, "approved")
            local priv_saved = tool_call(client, "profile", {operation = "put", profile_id = priv_id,
                expected_revision = 0, idempotency_key = priv_key, profile = priv_draft, approval_id = priv_approval})
            test.eq(priv_saved.ok, true, tostring(json.encode(priv_saved)))
            test.eq(assert(bounds.object(priv_saved.value)).revision, 1)
        end)

        test.it("refuses raw secret env literals, person-only options, denial, revocation and expiry", function()
            local client = pair_client("Policy client", WORKSPACE, {"bee.mcp:profiles"})

            -- Raw literal env values and person-only options are rejected before any approval is created.
            local secret_prop = tool_call(client, "profile", {operation = "propose", profile_id = "sec-" .. fresh(),
                expected_revision = 0, idempotency_key = fresh(),
                profile = agy_profile("Secret " .. fresh(), {provider = {model = "gemini-helium", env = {API_KEY = {kind = "literal", value = "sk-raw"}}}})})
            test.eq(secret_prop.ok, false)
            local yolo_prop = tool_call(client, "profile", {operation = "propose", profile_id = "yolo-" .. fresh(),
                expected_revision = 0, idempotency_key = fresh(),
                profile = agy_profile("Yolo " .. fresh(), {provider = {options = {dangerously_skip_permissions = true}}})})
            test.eq(yolo_prop.ok, false)

            -- Person denial prevents save.
            local denied_id, denied_key = "den-" .. fresh(), fresh()
            local denied_draft = agy_profile("Denied " .. fresh())
            local denied_prop = tool_call(client, "profile", {operation = "propose", profile_id = denied_id,
                expected_revision = 0, idempotency_key = denied_key, profile = denied_draft})
            test.eq(denied_prop.ok, true, tostring(json.encode(denied_prop)))
            local denied_approval = assert(bounds.id(assert(bounds.object(denied_prop.value)).approval_id))
            decide(WORKSPACE, denied_approval, "denied")
            local denied_status = tool_call(client, "profile", {operation = "status", approval_id = denied_approval})
            test.eq(assert(bounds.object(denied_status.value)).status, "denied")
            local denied_put = tool_call(client, "profile", {operation = "put", profile_id = denied_id,
                expected_revision = 0, idempotency_key = denied_key, profile = denied_draft, approval_id = denied_approval})
            test.eq(denied_put.ok, false)
            test.eq(assert(bounds.object(denied_put.error)).code, "DENIED")

            -- Revoking the decision grant between approval and save blocks save.
            local rev_id, rev_key = "rev-" .. fresh(), fresh()
            local rev_draft = agy_profile("Revoked grant " .. fresh())
            local rev_prop = tool_call(client, "profile", {operation = "propose", profile_id = rev_id,
                expected_revision = 0, idempotency_key = rev_key, profile = rev_draft})
            local rev_approval = assert(bounds.id(assert(bounds.object(rev_prop.value)).approval_id))
            decide(WORKSPACE, rev_approval, "approved")
            local dec_grant_id = rev_approval .. ":grant"
            local dec_grant = value(inbox_actor(WORKSPACE):call("bee.approvals.binding:grant", {operation = "read", grant_id = dec_grant_id}))
            value(inbox_actor(WORKSPACE):call("bee.approvals.binding:grant", {operation = "revoke", grant_id = dec_grant_id,
                expected_revision = assert(bounds.object(dec_grant.grant)).revision}))
            local rev_status = tool_call(client, "profile", {operation = "status", approval_id = rev_approval})
            test.eq(assert(bounds.object(rev_status.value)).status, "revoked")
            local rev_put = tool_call(client, "profile", {operation = "put", profile_id = rev_id,
                expected_revision = 0, idempotency_key = rev_key, profile = rev_draft, approval_id = rev_approval})
            test.eq(rev_put.ok, false)
            test.eq(assert(bounds.object(rev_put.error)).code, "DENIED")

            -- Expiry between approval and save blocks save.
            local exp_id, exp_key = "exp-" .. fresh(), fresh()
            local exp_draft = agy_profile("Expired effect " .. fresh())
            local exp_prop = tool_call(client, "profile", {operation = "propose", profile_id = exp_id,
                expected_revision = 0, idempotency_key = exp_key, profile = exp_draft})
            local exp_approval = assert(bounds.id(assert(bounds.object(exp_prop.value)).approval_id))
            decide(WORKSPACE, exp_approval, "approved")
            local db = assert(sql.get("bee:db"))
            assert(db:execute("UPDATE bee_approval_requests SET effect_admission_ms = 1 WHERE approval_id = ?", {exp_approval}))
            assert(db:execute("UPDATE bee_approval_grants SET until_ms = 1 WHERE grant_id = ?", {exp_approval .. ":grant"}))
            db:release()
            local exp_status = tool_call(client, "profile", {operation = "status", approval_id = exp_approval})
            test.eq(assert(bounds.object(exp_status.value)).status, "expired")
            local exp_put = tool_call(client, "profile", {operation = "put", profile_id = exp_id,
                expected_revision = 0, idempotency_key = exp_key, profile = exp_draft, approval_id = exp_approval})
            test.eq(exp_put.ok, false)
            test.eq(assert(bounds.object(exp_put.error)).code, "DENIED")

            -- Revoking the external client withdraws pending proposals and stops token access.
            local pending_id, pending_key = "wdr-" .. fresh(), fresh()
            local pending_prop = tool_call(client, "profile", {operation = "propose", profile_id = pending_id,
                expected_revision = 0, idempotency_key = pending_key, profile = agy_profile("Withdrawn " .. fresh())})
            local pending_approval = assert(bounds.id(assert(bounds.object(pending_prop.value)).approval_id))
            value(external.revoke(client.id, WORKSPACE))
            test.eq(read_approval(WORKSPACE, pending_approval).state, "withdrawn")
            local after_revoke = tool_call(client, "profile", {operation = "status", approval_id = pending_approval})
            test.is_true(tostring(json.encode(after_revoke)):find("revoked", 1, true) ~= nil)
        end)

        test.it("rejects stale credential generation across proposal, status and save", function()
            local client = pair_client("Gen client", WORKSPACE, {"bee.mcp:profiles"})
            local profile_id, key = "gen-" .. fresh(), fresh()
            local draft = agy_profile("Gen Profile " .. fresh())

            local proposed = tool_call(client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft})
            test.eq(proposed.ok, true, tostring(json.encode(proposed)))
            local gen1_approval = assert(bounds.id(assert(bounds.object(proposed.value)).approval_id))
            decide(WORKSPACE, gen1_approval, "approved")

            -- Advance credential generation from 1 to 2 and materialize a fresh gen-2 token.
            value(gateway.reissue({binding_id = client.binding_id, expected_generation = 1}))
            local auth = value(gateway.authorize_materialization({binding_id = client.binding_id, attempt_id = client.action, carrier_epoch = 1}))
            local minted = value(gateway.materialize({binding_id = client.binding_id, attempt_id = client.action, carrier_epoch = 1,
                materialization_key = assert(bounds.text(auth.materialization_key, 128))}))
            local gen2_token = assert(bounds.text(minted.token, 128))

            -- Old gen-1 token is refused immediately.
            local stale_token_reply = tool_call(client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft, approval_id = gen1_approval})
            test.is_true(tostring(json.encode(stale_token_reply)):find("replaced or revoked", 1, true) ~= nil, tostring(json.encode(stale_token_reply)))

            -- New gen-2 token on the same binding cannot use gen-1's approved proposal or reuse its key.
            local gen2_client: Client = {id = client.id, workspace = client.workspace, endpoint = client.endpoint,
                action = client.action, token = gen2_token, pairing_approval = client.pairing_approval, binding_id = client.binding_id}
            local stale_status = tool_call(gen2_client, "profile", {operation = "status", approval_id = gen1_approval})
            test.eq(stale_status.ok, false)
            test.eq(assert(bounds.object(stale_status.error)).code, "DENIED")
            test.is_true(tostring(assert(bounds.object(stale_status.error)).message):find("stale credential generation", 1, true) ~= nil)
            local stale_put = tool_call(gen2_client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft, approval_id = gen1_approval})
            test.eq(stale_put.ok, false)
            test.eq(assert(bounds.object(stale_put.error)).code, "DENIED")
            local reused_key = tool_call(gen2_client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = key, profile = draft})
            test.eq(reused_key.ok, false)
            test.eq(assert(bounds.object(reused_key.error)).code, "CONFLICT")

            -- Fresh gen-2 proposal with a new idempotency key succeeds after approval.
            local gen2_key = "gen2-" .. fresh()
            local gen2_prop = tool_call(gen2_client, "profile", {operation = "propose", profile_id = profile_id,
                expected_revision = 0, idempotency_key = gen2_key, profile = draft})
            test.eq(gen2_prop.ok, true, tostring(json.encode(gen2_prop)))
            local gen2_approval = assert(bounds.id(assert(bounds.object(gen2_prop.value)).approval_id))
            decide(WORKSPACE, gen2_approval, "approved")
            local gen2_saved = tool_call(gen2_client, "profile", {operation = "put", profile_id = profile_id,
                expected_revision = 0, idempotency_key = gen2_key, profile = draft, approval_id = gen2_approval})
            test.eq(gen2_saved.ok, true, tostring(json.encode(gen2_saved)))
            test.eq(assert(bounds.object(gen2_saved.value)).revision, 1)
        end)
    end)
end
return test.run_cases(define_tests)
