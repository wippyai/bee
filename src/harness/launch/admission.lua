-- MIT. Launch admission: admit a resolved plan for the authenticated
-- requester, obtaining its thread, its window session, and attempt-bound
-- grants and credentials in that requester's own authority. Every
-- acquisition keys on the request id, so a retry replays.
local funcs = require("funcs")
local process = require("process")
local security = require("security")
local bounds = require("bounds")
local canonical = require("canonical")
local definition = require("definition")
local folders = require("folders")
local store = require("store")
local setup = require("setup")
local harness_types = require("harness_types")
local placement_types = require("placement_types")
local credential_protocol = require("credential_protocol")
local continuation = require("continuation")
local interrupted = require("interrupted")
local identity = require("identity")
local ask = require("ask")
local M = {}
local resolution = require("resolution")
local part_request = require("part_request")
M.MAX_BRIEF_BYTES = part_request.MAX_BRIEF_BYTES
-- The refusal of a continuation while its earlier agent may still run; the
-- person can end it by saying the agent is gone.
M.HELD = "HELD"
-- The refusal while processes an ended agent started still run; the person
-- can end them.
M.LEFTOVERS = "LEFTOVERS"
local function recovery_code(reason: string?): string
    return reason == continuation.MAY_RUN and M.HELD or reason == continuation.LEFTOVERS and M.LEFTOVERS or "CONFLICT"
end
type Continuation = part_request.Continuation
type Request = part_request.Request
M.THREADS = "bee.threads.binding"
M.CREDENTIALS = "bee.credentials.binding"
type Admitted = {
    plan: resolution.Plan, request: harness_types.Request, requester: string,
    request_id: string, thread_id: string, action_id: string, attempt_id: string,
    session_ref: string?,
}
local actor = identity.actor

local function call(target: string, request: unknown): ({[string]: unknown}?, resolution.Reply?)
    local raw, err = funcs.call(target, request)
    if err or type(raw) ~= "table" then return nil, resolution.fail("UNAVAILABLE", target .. " did not answer") end
    local reply = bounds.object(raw)
    if not reply then return nil, resolution.fail("UNAVAILABLE", target .. " did not answer") end
    if not reply.ok then
        local fault = bounds.object(reply.error)
        local code = fault and bounds.id(fault.code) or "DENIED"
        return nil, resolution.fail(code or "DENIED", target .. ": " .. tostring(fault and fault.message))
    end
    local value = reply.value
    if type(value) ~= "table" then return {}, nil end
    return value, nil
end
local digest_of = canonical.digest

-- place is the folder a name of a workspace stands for, for a caller bound to
-- that workspace.
local function place(workspace: string, name: string, access: placement_types.Access, subpath: string?): (folders.Folder?, resolution.Reply?)
    local caller = security.actor()
    local meta = caller and bounds.object(caller:meta())
    if not meta or meta.workspace_id ~= workspace then return nil, resolution.fail("DENIED", "caller may not use folders of workspace " .. workspace) end
    local db, open_error = store.open()
    if not db then return nil, resolution.fail("STORAGE", open_error or "open node store") end
    local folder, code, refused = folders.find(db, workspace, name, access, subpath)
    db:release()
    if not folder then return nil, resolution.fail(code or "DENIED", refused or "folder " .. name .. " is unavailable") end
    return folder, nil
end
local function resource(workspace: string, name: string, purpose: placement_types.Purpose): (placement_types.ResourceGrant?, resolution.Reply?)
    local folder, refused = place(workspace, name, "write", nil)
    if not folder then return nil, refused end
    return {name = name, root_ref = folder.root_ref, subpath = folder.subpath, access = "write", purpose = purpose}, nil
end
local function invoke(target: string, input: {[string]: unknown}): (unknown, unknown) return funcs.call(target, input) end
-- attach_session gives a window its session. A start that may do more than
-- the session's last approved one waits here for the person.
local function attach_session(input: {[string]: unknown}): (string?, resolution.Reply?)
    local attached, refused = call("bee.threads.sessions.binding:attach", input)
    local approval = attached and bounds.id(attached.approval_id)
    if approval then
        local changes, changes_error = ask.changes()
        if not changes then return nil, resolution.fail("UNAVAILABLE", tostring(changes_error)) end
        local view, wait_error = ask.await(invoke, changes, approval)
        changes.close()
        if not view then return nil, resolution.fail("UNAVAILABLE", tostring(wait_error)) end
        if view.decision ~= "approved" then
            return nil, resolution.fail("DENIED", "This session's settings now allow more than you approved for it, and the restart was not approved.")
        end
        input.approval_id = approval
        attached, refused = call("bee.threads.sessions.binding:attach", input)
    end
    if not attached then return nil, refused end
    local session = bounds.id(attached.session)
    if not session then return nil, resolution.fail("UNAVAILABLE", "interactive session owner omitted its ref") end
    return session, nil
end
M.call = call
function M.identities(request_id: string): {action_id: string, attempt_id: string}
    return {action_id = "action:" .. request_id, attempt_id = "attempt:" .. request_id}
end

-- resolve: the plan a request names, which must be the one its caller chose
-- when the caller says which.
function M.resolve(request: Request): (resolution.Plan?, resolution.Reply?)
    local plan, refused = resolution.resolve(request.definition_ref, request.mode, request.workspace_id, request.saved_profile_id, request.saved_profile_revision, request.overrides)
    if not plan then return nil, refused end
    if request.expected_plan_digest and request.expected_plan_digest ~= plan.plan_digest then
        return nil, resolution.fail("CONFLICT", "the selected launch plan changed; resolve it again before starting")
    end
    return plan, nil
end
local function new_thread(request: Request, title: string): (string?, resolution.Reply?)
    local created, refused = call(M.THREADS .. ":create", {thread_id = "thread:" .. request.request_id, idempotency_key = "launch:" .. request.request_id .. ":thread", title = request.thread_title or title})
    return created and tostring(created.thread_id) or nil, refused
end
-- Opening is what a resolved plan says of its window's session: its title,
-- the existing thread it works on, and the choices it is admitted under.
type Opening = {title: string, thread_id: string?, admission: {[string]: unknown}}
function M.opening(plan: resolution.Plan): Opening
    local policy = plan.definition.thread_policy
    return {title = plan.title, thread_id = policy.kind == "named" and policy.thread_ref or nil, admission = resolution.session_admission(plan)}
end
-- window_session attaches one attempt to its session: the one the origin
-- request opened, which its first attach creates. Without an attempt it only
-- finds the session.
local function window_session(opening: Opening, thread_id: string?, attempt_id: string?, origin: string, session_key: string?): (string?, resolution.Reply?)
    return attach_session({admission = opening.admission, title = opening.title, thread_id = thread_id,
        attempt_id = attempt_id, origin_request_id = origin, operation_key = session_key or "window-session:" .. origin})
end
-- open gives a window its thread and session before its agent is needed. The
-- start that follows, under the same request, records what the agent runs.
function M.open(request: Request, opening: Opening): ({thread_id: string, session_ref: string}?, resolution.Reply?)
    local thread_id, refused = opening.thread_id, nil
    if not thread_id then thread_id, refused = new_thread(request, opening.title) end
    if not thread_id then return nil, refused end
    local session, attach_refused = window_session(opening, thread_id, M.identities(request.request_id).attempt_id, request.request_id, request.session_key)
    if not session then return nil, attach_refused end
    return {thread_id = thread_id, session_ref = session}, nil
end
-- admit: for the authenticated requester, settle the plan's thread, find the
-- folders it works in, select its credentials in the requester's
-- own authority, and return what planning freezes.
function M.admit(request: Request, plan: resolution.Plan, workdir: string?, session_operation_key: string?): (Admitted?, resolution.Reply?)
    local requester = actor()
    if not requester then return nil, resolution.fail("UNAUTHENTICATED", "no actor") end
    local launch, profile = plan.definition, plan.effective_profile
    if request.brief == "" and plan.mode ~= "window" then return nil, resolution.fail("INVALID", "a structured launch needs a nonempty brief") end
    if workdir and request.workdir and not resolution.overrides(plan, "workdir") then return nil, resolution.fail("FORBIDDEN", "the launch does not allow a workdir override") end
    local defined_thread = launch.thread_policy.kind == "named" and request.thread_id == launch.thread_policy.thread_ref
    local thread_override = request.thread_title ~= nil
        or (request.thread_id ~= nil and launch.thread_policy.kind ~= "caller" and not defined_thread)
    if thread_override and not resolution.overrides(plan, "thread") then return nil, resolution.fail("FORBIDDEN", "the launch does not allow a thread override") end
    if plan.choice.placement_binding.placement_kind == "docker" and plan.choice.placement_profile then
        local prepare_req: {[string]: unknown} = {placement_profile_ref = plan.choice.placement_profile.ref,
            workspace_id = request.workspace_id, progress_recipient = request.progress_recipient or tostring(process.pid())}
        if not request.origin_view then prepare_req.wait_ms = 5000 end
        if request.requester_session then prepare_req.requester_session = request.requester_session end
        local prepared, prepare_error = call("bee.placement.docker.binding:prepare_environment", prepare_req)
        if not prepared then return nil, prepare_error end
    end
    local ids = M.identities(request.request_id)
    local initial_resume = request.overrides and request.overrides.resume_ref or nil
    if initial_resume and plan.mode ~= "window" then
        return nil, resolution.fail("INVALID", "resuming an existing conversation requires a window profile")
    end
    local account_ref = profile.account
    if account_ref then
        if plan.mode ~= "window" then
            return nil, resolution.fail("INVALID", "named accounts require a window profile")
        end
        if plan.choice.placement_binding.placement_kind ~= "native" then
            return nil, resolution.fail("INVALID", "named accounts are supported on native placement only")
        end
        if plan.choice.binding.binding_id ~= "bee.drivers.agy.binding:binding" then
            return nil, resolution.fail("INVALID", "named accounts are currently supported for Antigravity (agy) only")
        end
    end
    local previous = request.continuation
    if previous and (#request.workspace_id ~= 32 or request.workspace_id:find("[^0-9a-f]")) then
        return nil, resolution.fail("CONFLICT", "saved windows belong to their canonical home workspace")
    end
    if previous and plan.mode ~= "window" then return nil, resolution.fail("INVALID", "launch continuation requires a window profile") end
    local thread_id = request.thread_id
    if launch.thread_policy.kind == "named" and not thread_override then thread_id = launch.thread_policy.thread_ref end
    if previous then
        if thread_id and thread_id ~= previous.thread_id then return nil, resolution.fail("CONFLICT", "the saved thread differs from the launch definition") end
        thread_id = previous.thread_id
        ids.action_id = M.identities(previous.origin_request_id).action_id
    end
    if not thread_id and not request.thread_title and launch.thread_policy.kind == "caller" then return nil, resolution.fail("INVALID", "definition expects the caller's thread") end
    local workdir_name = workdir
    if not workdir_name and launch.workdir_policy.kind == "declared_resource" then workdir_name = launch.workdir_policy.resource_ref end
    if launch.workdir_policy.kind == "required" and not workdir_name then return nil, resolution.fail("INVALID", "definition requires a working directory resource") end
    local session_resource = launch.session_resource
    if previous and not session_resource then return nil, resolution.fail("CONFLICT", "the launch definition has no retained session resource") end
    if session_resource and workdir_name == session_resource then
        return nil, resolution.fail("INVALID", "workdir resource duplicates the session resource")
    end
    -- A caller-selected or host-named existing thread is useful for fan-out,
    -- but it must be authorized before any session, project or credential
    -- resource is acquired. Carrier commits check membership again; this
    -- earlier read prevents a refused launch from leaving admission effects.
    if thread_id and not previous then
        local visible, thread_refused = call(M.THREADS .. ":get", {thread_id = thread_id})
        if not visible then return nil, thread_refused or resolution.fail("DENIED", "caller is not a member of the selected thread") end
        local membership = bounds.object(visible.membership)
        -- Threads authenticates this read as the caller and may resolve an attested application family to its active member.
        if not membership or membership.active ~= true then
            return nil, resolution.fail("DENIED", "caller is not an active member of the selected thread")
        end
    end
    -- Session authority is selected by the host definition. A retained
    -- session gets one stable digest-derived identity per launch request, while the
    -- default remains ephemeral and receives no session grant.
    local interactive_session: string? = nil
    if plan.mode == "window" and previous then
        local session, attach_error = window_session(M.opening(plan), thread_id, nil, previous.origin_request_id, session_operation_key)
        if not session then return nil, attach_error end
        interactive_session = session
    end
    local resources: {placement_types.ResourceGrant} = {}
    local session_ref: string? = nil
    -- A previous attempt the thread never recorded was admitted but never
    -- started: this window is the session's first start, not a continuation.
    local first_start = false
    if session_resource then
        local session_digest, session_error = digest_of({workspace_id = request.workspace_id,
            request_id = previous and previous.origin_request_id or request.request_id})
        if not session_digest then return nil, resolution.fail("UNAVAILABLE", tostring(session_error or "derive retained session identity")) end
        session_ref = interactive_session or "session:" .. session_digest
        if previous then
            -- Saved references grant nothing. Existing owner operations verify
            -- membership, exact producer/session, driver pins and completed
            -- cleanup before this request obtains any fresh grants.
            local recovery_request: continuation.Request = {thread_id = previous.thread_id,
                action_id = ids.action_id, attempt_id = ids.attempt_id, previous_attempt_id = previous.previous_attempt_id,
                owner_id = requester, session_ref = assert(session_ref), binding_ref = plan.choice.binding.binding_id,
                binding_digest = plan.choice.binding.binding_digest.entry, profile_id = plan.choice.profile.id, profile_digest = plan.choice.binding.profile_digest.entry,
                placement_binding_ref = plan.choice.placement_binding.binding_id, placement_binding_digest = plan.choice.placement_binding.binding_digest,
                placement_methods = plan.choice.placement_binding.methods}
            local recovered, recovery_error = interrupted.recover(recovery_request)
            if not recovered then return nil, resolution.fail(recovery_code(recovery_error), "cannot recover saved window: " .. tostring(recovery_error)) end
            local resume, resume_error = continuation.resolve_window(function(target: string, input: unknown): (unknown, string?)
                local reply, err = funcs.call(target, input)
                if err then return nil, tostring(err) end
                return reply, nil
            end, recovery_request)
            first_start = resume_error == continuation.NEVER_RECORDED
            if not resume and resume_error ~= continuation.NO_CONVERSATION and not first_start then
                return nil, resolution.fail(recovery_code(resume_error), "cannot resume saved window: " .. tostring(resume_error))
            end
        end
        local typed, grant_refused = resource(request.workspace_id, session_resource, "session")
        if not typed then return nil, grant_refused end
        resources[#resources + 1] = typed
    end
    for _, ref in ipairs(profile.bee.approval_leases or {}) do
        local _, refused = call("bee.approvals.binding:grant", {operation = "check", grant_id = ref .. ":grant", workspace_id = request.workspace_id})
        if refused then return nil, refused end
    end
    if not thread_id then
        local created, create_refused = new_thread(request, plan.title)
        if not created then return nil, create_refused end
        thread_id = created
    end
    if plan.mode == "window" then
        local session, attach_error = window_session(M.opening(plan), thread_id, ids.attempt_id, previous and previous.origin_request_id or request.request_id, session_operation_key)
        if not session then return nil, attach_error end
        interactive_session = session
        session_ref = interactive_session
    end
    local working: string? = nil
    if workdir_name then
        local typed, grant_refused = resource(request.workspace_id, workdir_name, "project")
        if not typed then return nil, grant_refused end
        if launch.workdir_policy.kind == "declared_resource" and workdir_name == launch.workdir_policy.resource_ref then
            local ws_dir, ws_error = setup.workspace_folder(request.workspace_id)
            if not ws_dir then return nil, resolution.fail("DENIED", ws_error or "workspace folder unavailable") end
            local grant_root_dir, root_error = folders.directory(typed.root_ref)
            if not grant_root_dir then return nil, resolution.fail("UNAVAILABLE", root_error or "workdir root unavailable") end
            local grant_dir = definition.join_subpath(grant_root_dir, typed.subpath)
            if not definition.contains_path(ws_dir, grant_dir) then
                return nil, resolution.fail("CONFLICT", "project working directory is outside the registered workspace folder")
            end
        end
        resources[#resources + 1] = typed
        working = workdir_name
    end
    local profile_grants: {placement_types.ProfileGrant} = {}
    for _, file in ipairs(profile.bee.files or {}) do
        local folder, refused = place(file.workspace_id, file.resource, file.access, file.subpath)
        if not folder then return nil, refused end
        profile_grants[#profile_grants + 1] = {workspace_id = file.workspace_id, name = file.resource, root_ref = folder.root_ref, subpath = folder.subpath, access = file.access}
    end
    local secrets: {credential_protocol.Secret} = {}
    local credentials = launch.credentials
    local selected_keys = plan.saved_profile_id ~= nil and profile.bee.credential_refs ~= nil
    for _, credential in ipairs(credentials) do
        -- Named agy accounts authenticate directly via official `bee account login agy NAME`
        -- in their isolated account home, never by cloning host agy_login tokens.
        if account_ref and credential == "agy_login" then goto continue_credential end
        local selected, select_refused = call(M.CREDENTIALS .. ":select", {workspace_id = request.workspace_id, name = credential, require_value = selected_keys})
        if not selected then return nil, select_refused end
        local secret, secret_error = credential_protocol.secret(selected)
        if not secret then return nil, resolution.fail("UNAVAILABLE", secret_error or "credential is malformed") end
        for name, value in pairs(profile.provider.env or {}) do
            if value.kind == "credential" and value.credential_ref == credential and (secret.form ~= "environment" or secret.destination ~= name) then
                return nil, resolution.fail("DENIED", "provider.env." .. name .. ": credential broker destination differs; references cannot retarget credentials")
            elseif value.kind == "literal" and secret.form == "environment" and secret.destination == name then
                return nil, resolution.fail("DENIED", "provider.env." .. name .. ": literal conflicts with an admitted credential")
            end
        end
        secrets[#secrets + 1] = secret
        ::continue_credential::
    end
    local launch_opts: placement_types.WorkdirOptions? = profile.worktree == "dedicated" and {worktree = "dedicated"} or launch.options
    local carrier_request: harness_types.Request = {title = plan.title, request_key = request.request_id, choice = plan.choice, profile_grants = profile_grants, thread_id = thread_id, action_id = ids.action_id, attempt_id = ids.attempt_id,
        owner_id = requester, owner_incarnation = 1, parent_action_id = request.parent_action_id, brief = request.brief, resources = resources, environment = {},
        working_directory = working, secrets = secrets, workspace_id = request.workspace_id, session_ref = session_ref, account_ref = account_ref, resume_ref = initial_resume,
        previous_attempt_id = previous and not first_start and previous.previous_attempt_id or nil, origin_view = request.origin_view, options = launch_opts}
    return {plan = plan, request = carrier_request, requester = requester, request_id = request.request_id,
        thread_id = thread_id, action_id = ids.action_id, attempt_id = ids.attempt_id, session_ref = session_ref}, nil
end
return M
