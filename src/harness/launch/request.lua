-- MIT. What a caller asks to start, decoded once at the entry point.
local bounds = require("bounds")
local record_bounds = require("record_bounds")
local definition = require("definition")
local profiles = require("profiles")
local M = {}
M.MAX_BRIEF_BYTES = 16384
type Overrides = profiles.Overrides
-- A folder under a root the host admits, or the name the workspace gives one.
type Folder = {root_ref: string, path: string}
type Workdir = string | Folder
type OriginView = {view_id: string, instance_id: string}
type Continuation = {origin_request_id: string, previous_attempt_id: string, thread_id: string}
type Request = {overrides: profiles.Overrides?,
    saved_profile_id: string?,
    saved_profile_revision: integer?,
    request_id: string,
    definition_ref: string,
    workspace_id: string,
    brief: string,
    mode: string?,
    workdir: Workdir?,
    thread_id: string?,
    thread_title: string?,
    expected_plan_digest: string?,
    continuation: Continuation?,
    parent_action_id: string?,
    origin_view: OriginView?,
    requester_session: string?,
    -- The key a window's session is opened under.
    session_key: string?,
    -- The process that shows how a container image is being prepared.
    progress_recipient: string?,
}
function M.decode_request(value: unknown): (Request?, string?)
    local object = bounds.object(value)
    if not object then return nil, "request must be an object" end
    local unknown_field = bounds.fields(object, {"request_id", "definition_ref", "workspace_id", "brief", "overrides", "mode", "workdir", "thread_id", "thread_title", "expected_plan_digest", "continuation", "saved_profile_id", "saved_profile_revision", "parent_action_id", "origin_view", "requester_session", "session_key", "progress_recipient"})
    if unknown_field then return nil, unknown_field end
    local spawn_overrides, override_error = profiles.overrides(object.overrides)
    if not spawn_overrides then return nil, override_error end
    local request_id, definition_ref, workspace_id = bounds.id(object.request_id), bounds.id(object.definition_ref), bounds.id(object.workspace_id)
    if not request_id then return nil, "request_id is not an identifier" end
    if not definition_ref then return nil, "definition_ref is not an identifier" end
    if not workspace_id then return nil, "workspace_id is not an identifier" end
    local saved_id, saved_revision = bounds.id(object.saved_profile_id), bounds.count(object.saved_profile_revision)
    if object.saved_profile_id ~= nil or object.saved_profile_revision ~= nil then
        if not saved_id or (object.continuation == nil and object.saved_profile_revision == nil) or (object.saved_profile_revision ~= nil and (not saved_revision or saved_revision < 1)) then
            return nil, "saved profile needs identity and positive revision"
        end
    end
    local brief = bounds.text(object.brief, M.MAX_BRIEF_BYTES)
    if not brief then return nil, "brief must be bounded text" end
    -- The causally parent action, when an agent started this launch. It is
    -- recorded on the child's admitted action and narrows nothing by itself.
    local parent_action_id: string? = nil
    if object.parent_action_id ~= nil then
        parent_action_id = bounds.id(object.parent_action_id)
        if not parent_action_id then return nil, "parent_action_id is not an identifier" end
    end
    local mode: string? = nil
    if object.mode ~= nil then
        mode = bounds.member(object.mode, definition.MODES)
        if not mode then return nil, "mode must be window, session or batch" end
    end
    local workdir: Workdir? = nil
    if object.workdir ~= nil then
        workdir = definition.resource_name(object.workdir) or profiles.workdir(object.workdir)
        if not workdir then return nil, "workdir must be a folder name or {root_ref, path} with a path inside the root" end
    end
    local thread_id: string? = nil
    if object.thread_id ~= nil then
        thread_id = bounds.id(object.thread_id)
        if not thread_id then return nil, "thread_id is not an identifier" end
    end
    -- A new thread under the caller's title, instead of an existing one.
    local thread_title: string? = nil
    if object.thread_title ~= nil then
        thread_title = bounds.line(object.thread_title, record_bounds.MAX_TITLE_BYTES)
        if not thread_title then return nil, "thread_title must be one line of bounded text" end
        if thread_id then return nil, "thread_id and thread_title are exclusive" end
    end
    local origin_view: OriginView? = nil
    if object.origin_view ~= nil then
        local declared = bounds.object(object.origin_view)
        if not declared or bounds.fields(declared, {"view_id", "instance_id"}) then return nil, "origin_view must contain only view_id and instance_id" end
        local view_id, instance_id = bounds.id(declared.view_id), bounds.id(declared.instance_id)
        if not view_id or not instance_id then return nil, "origin_view needs view_id and instance_id identifiers" end
        origin_view = {view_id = view_id, instance_id = instance_id}
    end
    local expected_plan_digest: string? = nil
    if object.expected_plan_digest ~= nil then
        local digest = bounds.text(object.expected_plan_digest, 64)
        if not digest or #digest ~= 64 or not digest:match("^[0-9a-f]+$") then
            return nil, "expected_plan_digest must be a lowercase SHA-256 hex digest"
        end
        expected_plan_digest = digest
    end
    local requester_session: string? = nil
    if object.requester_session ~= nil then
        requester_session = bounds.id(object.requester_session)
        if not requester_session or not requester_session:match("^bs:") then return nil, "requester_session is not a session identifier" end
    end
    local session_key: string? = nil
    if object.session_key ~= nil then
        session_key = bounds.line(object.session_key, 128)
        if not session_key or session_key == "" then return nil, "session_key must be one short line" end
    end
    local progress_recipient: string? = nil
    if object.progress_recipient ~= nil then
        progress_recipient = bounds.line(object.progress_recipient, 512)
        if not progress_recipient or progress_recipient == "" then return nil, "progress_recipient must be a process address" end
    end
    local previous: Continuation? = nil
    if object.continuation ~= nil then
        local source = bounds.object(object.continuation)
        if not source then return nil, "continuation must be an object" end
        local field = bounds.fields(source, {"origin_request_id", "previous_attempt_id", "thread_id"})
        if field then return nil, "continuation: " .. field end
        local origin = bounds.id(source.origin_request_id)
        local attempt = bounds.id(source.previous_attempt_id)
        local thread = bounds.id(source.thread_id)
        if not origin or not attempt or not thread then return nil, "continuation needs bounded origin, attempt and thread identifiers" end
        if brief ~= "" then return nil, "window continuation cannot replay a brief" end
        if thread_id or thread_title then return nil, "continuation cannot override its thread" end
        previous = {origin_request_id = origin, previous_attempt_id = attempt, thread_id = thread}
    end
    return {request_id = request_id, definition_ref = definition_ref, workspace_id = workspace_id, brief = brief, mode = mode, workdir = workdir, thread_id = thread_id,
        overrides = object.overrides ~= nil and spawn_overrides or nil, thread_title = thread_title, saved_profile_id = saved_id, saved_profile_revision = saved_revision,
        expected_plan_digest = expected_plan_digest, continuation = previous, parent_action_id = parent_action_id, origin_view = origin_view, requester_session = requester_session,
        session_key = session_key, progress_recipient = progress_recipient}, nil
end
return M
