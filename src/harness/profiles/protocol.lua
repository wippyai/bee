local bounds = require("bounds")
local canonical = require("canonical")
local json = require("json")
local access = require("access")
local profile_values = require("profile_values")
local placement_profiles = require("placement_profiles")
local M = {}
M.SCHEMA = "bee.agent-profile@3"
M.PRIOR = "bee.agent-profile@2"
M.RETIRED = {"presentation", "budgets", "supervision"}
M.MAX_OPTIONS = 128
M.MAX_NAME_BYTES = 80
type Context = {[string]: string | number | boolean}
type Object = {[string]: unknown}
type Workdir = {root_ref: string, path: string}
type Thread = {thread_id: string}
type EnvValue = {kind: "literal", value: string} | {kind: "credential", credential_ref: string}
type Provider = {model: string?, effort: string?, permission_mode: string?, tool_allow: {string}?, tool_deny: {string}?,
    system_prompt_append: string?, env: {[string]: EnvValue}?, options: Object?}
type Scope = access.Scope
type Mcp = access.Mcp
type File = access.File
type Workspace = access.Workspace
type Bee = access.Bee
type Placement = {kind: "native", home: "private" | "machine"} | {kind: "docker", profile_ref: string, overrides: Object?}
type Profile = {schema_revision: string, definition_ref: string, driver_binding_ref: string, name: string,
    provider: Provider, bee: Bee, placement: Placement?, account: string?, worktree: string?, active_traits: {string}?, requestable: {string}?, role: string?, context: Context?,
    workdir: Workdir?, thread: Thread?, agent_ref: string?, owner_component_revision: integer?, spec_digest: string?}
type Request = {operation: string, workspace_id: string, profile_id: string, profile: Profile?, expected_revision: integer,
    idempotency_key: string, approval_id: string?, after_key: string, expected_cursor: integer?, limit: integer, definition_ref: string?, query: string?, sort: string?}
-- The provider options a profile names itself; every other option of the
-- driver's schema sits in provider.options.
M.NAMED_OPTIONS = {"model", "effort", "permission_mode", "tool_allow", "tool_deny", "env"}
local MAX_STRINGS = 64
local MAX_STRING_BYTES = 512
local function strings(value: unknown, label: string): ({string}?, string?)
    return bounds.unique_lines(value, label, MAX_STRINGS, MAX_STRING_BYTES)
end
function M.context(value: unknown): (Context?, string?)
    local raw = bounds.object(value)
    if not raw then return nil, "context must be a scalar map" end
    local result: Context = {}
    local count = 0
    for key, item in pairs(raw) do
        count = count + 1
        if count > 24 then return nil, "context exceeds 24 keys" end
        if not bounds.line(key, 128) or key == "" then return nil, "context key must contain 1 to 128 printable bytes" end
        if key:sub(1, 4) == "bee." then return nil, "reserved context key " .. key end
        if type(item) == "string" or type(item) == "boolean" then result[key] = item
        elseif type(item) == "number" and item == item and item ~= math.huge and item ~= -math.huge then result[key] = item
        else return nil, "context." .. key .. " must be a finite scalar" end
    end
    if not canonical.encode(result, 8192, 2) then return nil, "context exceeds 8192 encoded bytes" end
    return result, nil
end
function M.provider(value: unknown): (Provider?, string?)
    local raw = bounds.object(value)
    if not raw or bounds.fields(raw, {"model", "effort", "permission_mode", "tool_allow", "tool_deny", "system_prompt_append", "env", "options"}) then return nil, "provider has undeclared named fields" end
    local result: Provider = {}
    for _, field in ipairs({"model", "effort", "permission_mode"}) do
        if raw[field] ~= nil then
            local text = bounds.line(raw[field], 512)
            if not text or text == "" then return nil, "provider." .. field .. " must be bounded text" end
            if field == "model" then result.model = text elseif field == "effort" then result.effort = text else result.permission_mode = text end
        end
    end
    for _, field in ipairs({"tool_allow", "tool_deny"}) do
        if raw[field] ~= nil then
            local list, err = strings(raw[field], "provider." .. field)
            if not list then return nil, err end
            if field == "tool_allow" then result.tool_allow = list else result.tool_deny = list end
        end
    end
    if raw.system_prompt_append ~= nil then
        local text = bounds.text(raw.system_prompt_append, 4096)
        if not text or text:find("[%z\1-\8\11\12\14-\31\127]") then return nil, "provider.system_prompt_append must be bounded prompt text" end
        result.system_prompt_append = text
    end
    if raw.env ~= nil then
        local env = bounds.object(raw.env)
        if not env then return nil, "provider.env must be an object" end
        local values: {[string]: EnvValue} = {}
        local count = 0
        for name, value in pairs(env) do
            count = count + 1
            if count > 64 or not name:match("^[A-Z][A-Z0-9_]*$") or name:match("^BEE_") or name == "HOME" or name == "PATH" or name:match("_HOME$") then return nil, "provider.env has a reserved or invalid name" end
            local item = bounds.object(value)
            if not item then return nil, "provider.env." .. name .. " must be a typed value" end
            if item.kind == "literal" and not bounds.fields(item, {"kind", "value"}) then
                local text = bounds.text(item.value, 4096)
                if not text or text:find("%z") then return nil, "invalid environment literal" end
                values[name] = {kind = "literal", value = text}
            elseif item.kind == "credential" and not bounds.fields(item, {"kind", "credential_ref"}) then
                local ref = bounds.id(item.credential_ref)
                if not ref then return nil, "invalid environment credential reference" end
                values[name] = {kind = "credential", credential_ref = ref}
            else return nil, "environment values must be literal or credential" end
        end
        result.env = values
    end
    if raw.options ~= nil then
        local options = bounds.object(raw.options)
        local encoded = options and canonical.encode(options)
        if not options or not encoded or #encoded > 8192 then return nil, "provider.options must be bounded JSON" end
        local count = 0
        for name in pairs(options) do
            count = count + 1
            if count > M.MAX_OPTIONS or not name:match("^[a-z][a-z0-9_]*$") or name == "system_prompt_append" or bounds.member(name, M.NAMED_OPTIONS) then return nil, "provider.options repeats or invalidates a named field" end
        end
        local decoded, decode_error = json.decode(encoded)
        local copied = bounds.object(decoded)
        if decode_error or not copied then return nil, "provider.options must be JSON" end
        result.options = copied
    end
    return result, nil
end
M.bee = access.decode
-- A folder under an admitted node root: the root's ref and a relative path
-- that stays inside it.
function M.workdir(value: unknown): Workdir?
    local item = bounds.object(value)
    local root = item and bounds.id(item.root_ref)
    local path = item and bounds.subpath(item.path)
    if not item or not root or not path or bounds.fields(item, {"root_ref", "path"}) then return nil end
    return {root_ref = root, path = path}
end
type Overrides = {name: string?, role: string?, traits: {string}?, context: Context?, workdir: Workdir?, worktree: string?, workspace: string?, input: unknown, resume_ref: string?, account: string?}
-- A field is one thing a profile holds, declared once: how its value is
-- decoded, what a person reads of it when an agent proposes the profile, and
-- the title and bound a form shows. start marks what a start may set over the
-- profile it starts from.
type Field = {id: string, title: string, limit: integer?, start: boolean?,
    decode: (value: unknown) -> (unknown, string?), shown: ((profile: Profile) -> {string})?}
-- role is the trimmed role, absent when it is blank.
function M.role(value: unknown): (string?, string?)
    local role = bounds.text(value, 256)
    if not role or role:find("%c") then return nil, "role must contain at most 256 printable bytes" end
    local trimmed = role:match("^%s*(.-)%s*$") or ""
    if trimmed == "" then return nil, nil end
    return trimmed, nil
end

function M.placement(value: unknown): (Placement?, string?)
    if value == nil then return nil, nil end
    local placement = bounds.object(value)
    if not placement then return nil, "placement must be native or docker" end
    if placement.kind == "native" and not bounds.fields(placement, {"kind", "home"}) then
        if placement.home == "private" then return {kind = "native", home = "private"}
        elseif placement.home == "machine" then return {kind = "native", home = "machine"}
        else return nil, "placement.home must be private or machine" end
    elseif placement.kind == "docker" and not bounds.fields(placement, {"kind", "profile_ref", "overrides"}) then
        local ref = bounds.id(placement.profile_ref)
        if not ref then return nil, "Docker placement requires profile_ref" end
        local overrides = placement.overrides ~= nil and bounds.object(placement.overrides) or nil
        if placement.overrides ~= nil and not overrides then return nil, "Docker overrides must be an object" end
        if overrides and bounds.fields(overrides, {"image", "user", "network_policy_ref", "limits", "mounts", "tmpfs", "working_directory", "environment_policy_ref"}) then return nil, "Docker overrides has unknown fields" end
        if overrides then
            local encoded = canonical.encode(overrides, 8192, 8)
            if not encoded then return nil, "Docker overrides exceed the JSON bound" end
            local decoded, decode_error = json.decode(encoded)
            overrides = bounds.object(decoded)
            if decode_error or not overrides then return nil, "Docker overrides must be JSON" end
        end
        return {kind = "docker", profile_ref = ref, overrides = overrides}
    else return nil, "placement must be native or docker" end

end
-- A recorded v2 profile in the current schema: the same fields without the
-- retired presentation, budgets and supervision. Other values pass unchanged.
function M.upgrade(value: unknown): unknown
    local raw = bounds.object(value)
    if not raw or raw.schema_revision ~= M.PRIOR then return value end
    local result: Object = {}
    for key, item in pairs(raw) do
        if not bounds.member(key, M.RETIRED) then result[key] = item end
    end
    result.schema_revision = M.SCHEMA
    return result
end
local INVISIBLE = {"\194[\128-\159]", "\226\128[\139-\143\168-\174]", "\226\129[\166-\169]", "\239\187\191"}
-- name is one printable line: no control characters, including the Unicode
-- ones that move the cursor or reorder text, and not only spaces.
function M.name(value: unknown): string?
    local line = bounds.line(value, M.MAX_NAME_BYTES)
    if not line or line:match("^%s*$") then return nil end
    for _, pattern in ipairs(INVISIBLE) do
        if line:find(pattern) then return nil end
    end
    return line
end
local function trimmed(name: string): string
    return (name:match("^%s*(.-)%s*$")) or name
end
-- Two profile names are the same when they differ only in letter case or
-- surrounding spaces; a driver's saved profiles carry distinct names.
function M.same_name(left: string, right: string): boolean
    return trimmed(left):lower() == trimmed(right):lower()
end
-- The name Bee proposes for a profile: its agent's title and where it runs.
function M.default_name(title: string, docker: boolean): string
    local suffix = docker and " · Docker" or " · local"
    return M.bounded_name(title, suffix)
end
-- name, or name followed by the first number that no taken name holds.
function M.free_name(name: string, taken: {string}): string
    local function used(candidate: string): boolean
        for _, other in ipairs(taken) do
            if M.same_name(other, candidate) then return true end
        end
        return false
    end
    if not used(name) then return name end
    local base = trimmed(name)
    for number = 2, #taken + 2 do
        local candidate = M.bounded_name(base, " " .. tostring(number))
        if not used(candidate) then return candidate end
    end
    return name
end
-- base shortened at a character boundary so base .. suffix fits a name.
function M.bounded_name(base: string, suffix: string): string
    local room = M.MAX_NAME_BYTES - #suffix
    if #base <= room then return base .. suffix end
    local lead = room
    while lead > 1 and base:byte(lead) >= 128 and base:byte(lead) < 192 do lead = lead - 1 end
    local first = base:byte(lead)
    local width = first >= 240 and 4 or first >= 224 and 3 or first >= 192 and 2 or 1
    local cut = base:sub(1, lead + width - 1 <= room and room or lead - 1)
    return trimmed(cut) .. suffix
end
local function list(items: {string}?): string
    return items and #items > 0 and table.concat(items, ", ") or "none"
end
local function sorted(map: Object): {string}
    local keys: {string} = {}
    for key in pairs(map) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end
local function provider_shown(profile: Profile): {string}
    local provider = profile.provider
    local lines: {string} = {"Model: " .. (provider.model or "default")}
    if provider.effort then lines[#lines + 1] = "Effort: " .. provider.effort end
    if provider.permission_mode then lines[#lines + 1] = "Permission mode: " .. provider.permission_mode end
    if provider.tool_allow and #provider.tool_allow > 0 then lines[#lines + 1] = "Provider allow: " .. list(provider.tool_allow) end
    if provider.tool_deny and #provider.tool_deny > 0 then lines[#lines + 1] = "Provider deny: " .. list(provider.tool_deny) end
    if provider.options and next(provider.options) ~= nil then lines[#lines + 1] = "Provider options: " .. (canonical.encode(provider.options) or "{}") end
    if provider.env and next(provider.env) ~= nil then
        local refs: {string} = {}
        for _, name in ipairs(sorted(provider.env)) do
            local entry = provider.env[name]
            if entry and entry.kind == "credential" then refs[#refs + 1] = name .. "=credential:" .. entry.credential_ref end
        end
        lines[#lines + 1] = "Environment credentials: " .. list(refs)
    end
    if provider.system_prompt_append and provider.system_prompt_append ~= "" then
        lines[#lines + 1] = "Instructions: " .. provider.system_prompt_append:gsub("%c", " "):sub(1, 240)
    end
    return lines
end
local function placement_shown(profile: Profile): {string}
    local placement = profile.placement
    if not placement then return {"Placement: default"} end
    if placement.kind == "native" then return {"Placement: native (" .. placement.home .. " home)"} end
    local overrides = placement.overrides and next(placement.overrides) ~= nil and " overrides " .. (canonical.encode(placement.overrides) or "{}") or ""
    return {"Placement: docker (" .. placement.profile_ref .. ")" .. overrides}
end
local function bee_shown(profile: Profile): {string}
    local bee = profile.bee
    local tools: {string}, workspaces: {string}, files: {string} = {}, {}, {}
    for _, item in ipairs(bee.mcp or {}) do
        tools[#tools + 1] = item.tool .. (next(item.scope) ~= nil and (" " .. (canonical.encode(item.scope) or "{}")) or "")
    end
    for _, item in ipairs(bee.workspaces or {}) do workspaces[#workspaces + 1] = item.workspace_id .. " (" .. table.concat(item.operations, ", ") .. ")" end
    for _, file in ipairs(bee.files or {}) do
        files[#files + 1] = file.access .. " " .. file.workspace_id .. "/" .. file.resource .. ":" .. (file.subpath == "" and "." or file.subpath)
    end
    local lines: {string} = {"Folder grants: " .. (#files > 0 and table.concat(files, "; ") or "none"),
        "MCP tools: " .. (#tools > 0 and table.concat(tools, "; ") or "none"),
        "Workspace access: " .. (#workspaces > 0 and table.concat(workspaces, "; ") or "current workspace only"),
        "Permission answers: " .. (bee.permission_answers or "default")}
    if bee.credential_refs and #bee.credential_refs > 0 then lines[#lines + 1] = "Credential refs: " .. list(bee.credential_refs) end
    if bee.approval_leases and #bee.approval_leases > 0 then lines[#lines + 1] = "Approval leases: " .. list(bee.approval_leases) end
    return lines
end
local function identifier(name: string): (value: unknown) -> (unknown, string?)
    return function(value: unknown): (unknown, string?)
        local id = bounds.id(value)
        return id, not id and name .. " must be an identifier" or nil
    end
end
local function traits(name: string): (value: unknown) -> (unknown, string?)
    return function(value: unknown): (unknown, string?)
        local ids, err = bounds.ids(value, true)
        if not ids or #ids > 16 then return nil, err or name .. " exceeds 16 traits" end
        return ids, nil
    end
end
local RESUME: Field = {id = "resume_ref", title = "Resume ID", limit = 128, start = true, decode = function(value: unknown): (unknown, string?)
    local ref = bounds.id(value)
    if not ref or #ref > 128 or not ref:match("^[A-Za-z0-9][A-Za-z0-9._:-]*$") then return nil, "resume_ref must be a bounded conversation identifier" end
    return ref, nil
end}
M.FIELDS = {
    {id = "definition_ref", title = "Definition", decode = identifier("definition_ref"), shown = function(profile: Profile): {string} return {"Definition: " .. profile.definition_ref} end},
    {id = "driver_binding_ref", title = "Driver", decode = identifier("driver_binding_ref"), shown = function(profile: Profile): {string} return {"Driver: " .. profile.driver_binding_ref} end},
    {id = "name", title = "Name", limit = M.MAX_NAME_BYTES, start = true, decode = function(value: unknown): (unknown, string?)
        local name = M.name(value)
        return name, not name and "name must contain 1 to " .. tostring(M.MAX_NAME_BYTES) .. " printable bytes" or nil
    end},
    {id = "role", title = "Role", limit = 256, start = true, decode = M.role, shown = function(profile: Profile): {string} return {"Role: " .. (profile.role or "none")} end},
    {id = "account", title = "Account", limit = 32, start = true, decode = function(value: unknown): (unknown, string?)
        local name = bounds.id(value)
        if not name or name == "default" or #name > 32 or not name:match("^[a-z0-9][a-z0-9._-]*$") then
            return nil, "account must be 1-32 lowercase letters, digits, '.', '_' or '-' (not 'default')"
        end
        return name, nil
    end, shown = function(profile: Profile): {string} return profile.account and {"Account: " .. profile.account} or {} end},
    {id = "provider", title = "Provider", decode = M.provider, shown = provider_shown},
    {id = "context", title = "Context", start = true, decode = M.context, shown = function(profile: Profile): {string}
        local parts: {string} = {}
        for _, key in ipairs(sorted(profile.context or {})) do parts[#parts + 1] = key .. "=" .. tostring((profile.context or {})[key]) end
        return {"Context: " .. list(parts)}
    end},
    {id = "workdir", title = "Folder", start = true, decode = function(value: unknown): (unknown, string?)
        local workdir = M.workdir(value)
        return workdir, not workdir and "workdir must be a path inside an admitted root" or nil
    end, shown = function(profile: Profile): {string}
        local workdir = profile.workdir
        return {"Working folder: " .. (workdir and workdir.root_ref .. ":" .. (workdir.path == "" and "." or workdir.path) or "workspace default")}
    end},
    {id = "worktree", title = "Worktree", limit = 16, start = true, decode = function(value: unknown): (unknown, string?)
        return value == "dedicated" and value or nil, value ~= "dedicated" and "worktree must be 'dedicated'" or nil
    end, shown = function(profile: Profile): {string} return profile.worktree and {"Worktree: " .. profile.worktree .. " git worktree"} or {} end},
    {id = "placement", title = "Placement", decode = M.placement, shown = placement_shown},
    {id = "thread", title = "Thread", decode = function(value: unknown): (unknown, string?)
        local item = bounds.object(value)
        local id = item and bounds.id(item.thread_id)
        if not item or not id or bounds.fields(item, {"thread_id"}) then return nil, "thread must be {thread_id}" end
        return {thread_id = id}, nil
    end, shown = function(profile: Profile): {string} return profile.thread and {"Thread: " .. profile.thread.thread_id} or {} end},
    {id = "bee", title = "Bee", decode = M.bee, shown = bee_shown},
    {id = "active_traits", title = "Active traits", decode = traits("active_traits"), shown = function(profile: Profile): {string} return {"Active traits: " .. list(profile.active_traits)} end},
    {id = "requestable", title = "Requestable traits", decode = traits("requestable"), shown = function(profile: Profile): {string} return {"Requestable traits: " .. list(profile.requestable)} end},
    {id = "agent_ref", title = "Agent", decode = identifier("agent_ref"), shown = function(profile: Profile): {string} return profile.agent_ref and {"Agent: " .. profile.agent_ref} or {} end},
    {id = "owner_component_revision", title = "Agent revision", decode = function(value: unknown): (unknown, string?)
        local revision = bounds.count(value)
        if not revision or revision < 1 then return nil, "owner_component_revision must be a positive integer" end
        return revision, nil
    end},
    {id = "spec_digest", title = "Agent digest", decode = function(value: unknown): (unknown, string?)
        local digest = bounds.digest_hex(value)
        return digest, not digest and "spec_digest must be a lowercase SHA-256 hex digest" or nil
    end},
} :: {Field}
-- What a start sets: the fields it may override and what only a start names.
local START: {Field} = {RESUME,
    {id = "traits", title = "Traits", start = true, decode = traits("traits")},
    {id = "workspace", title = "Workspace", start = true, decode = function(value: unknown): (unknown, string?)
        local workspace = bounds.text(value, 32)
        if not workspace or #workspace ~= 32 or workspace:find("[^0-9a-f]") then return nil, "workspace must be a canonical workspace ID" end
        return workspace, nil
    end},
    {id = "input", title = "Input", start = true, decode = function(value: unknown): (unknown, string?)
        if type(value) == "string" and #value <= 16384 then return value, nil end
        local input = bounds.object(value)
        if not input or bounds.fields(input, {"schema", "value"}) or not bounds.id(input.schema) or not canonical.encode(input.value, 65536, 16) then
            return nil, "input must be bounded text or {schema, value}"
        end
        return input, nil
    end},
}
for _, field in ipairs(M.FIELDS) do if field.start then START[#START + 1] = field end end
function M.field(id: string): Field
    for _, fields in ipairs({M.FIELDS, START}) do
        for _, field in ipairs(fields) do if field.id == id then return field end end
    end
    error("a profile has no field " .. id)
end
local function decode_fields(fields: {Field}, raw: Object): (Object?, string?)
    local names: {string} = {}
    for _, field in ipairs(fields) do names[#names + 1] = field.id end
    local extra = bounds.fields(raw, names)
    if extra then return nil, extra end
    local result: Object = {}
    for _, field in ipairs(fields) do
        if raw[field.id] ~= nil then
            local value, err = field.decode(raw[field.id])
            if err then return nil, err end
            result[field.id] = value
        end
    end
    return result, nil
end
function M.overrides(value: unknown): (Overrides?, string?)
    if value == nil then return {}, nil end
    local raw = bounds.object(value)
    if not raw then return nil, "invalid spawn overrides" end
    local result, err = decode_fields(START, raw)
    if not result then return nil, err end
    return result :: Overrides, nil
end
-- shown is what a person reads of the named fields a profile holds.
function M.shown(profile: Profile, ids: {string}): {string}
    local lines: {string} = {}
    for _, id in ipairs(ids) do
        local shown = M.field(id).shown
        for _, line in ipairs(shown and (profile :: Object)[id] ~= nil and shown(profile) or {}) do lines[#lines + 1] = line end
    end
    return lines
end
-- describe is every line a person reads of a profile before approving it.
function M.describe(profile: Profile): {string}
    local lines: {string} = {}
    for _, field in ipairs(M.FIELDS) do
        for _, line in ipairs(field.shown and field.shown(profile) or {}) do lines[#lines + 1] = line end
    end
    return lines
end
function M.profile(value: unknown): (Profile?, string?)
    local raw = bounds.object(value)
    if not raw then return nil, "profile must be an object" end
    if raw.schema_revision ~= M.SCHEMA then return nil, "profile.schema_revision must be " .. M.SCHEMA end
    local input: Object = {}
    for key, item in pairs(raw) do if key ~= "schema_revision" then input[key] = item end end
    local driver, stored = bounds.id(raw.driver_binding_ref), bounds.object(raw.provider)
    if driver and stored and stored.schema_ref then
        local placement, placement_error = M.placement(raw.placement)
        if placement_error then return nil, placement_error end
        local option_placement, option_placement_error = placement_profiles.placement(placement and placement.kind == "docker" and placement.profile_ref or nil)
        if not option_placement then return nil, option_placement_error end
        local decoded, invalid = profile_values.decode(driver, stored, option_placement)
        if not decoded then return nil, invalid end
        input.provider = decoded
    end
    local result, err = decode_fields(M.FIELDS, input)
    if not result then return nil, err end
    for _, required in ipairs({"definition_ref", "driver_binding_ref", "name", "provider", "bee"}) do
        if result[required] == nil then return nil, "profile requires " .. required end
    end
    result.schema_revision = M.SCHEMA
    return result :: Profile, nil
end

function M.storage(profile: Profile): (Object?, string?)
    local option_placement, placement_error = placement_profiles.placement(profile.placement and profile.placement.kind == "docker" and profile.placement.profile_ref or nil)
    if not option_placement then return nil, placement_error end
    local provider, err = profile_values.encode(profile.driver_binding_ref, profile.provider, option_placement)
    if not provider then return nil, err end
    local result: Object = {}
    for key, value in pairs(profile) do result[key] = value end
    result.provider = provider
    return result, nil
end

type LaunchPreferences = {context: Context?, requestable: {string}?, active_traits: {string}?, authority_grant_id: string?, docker_overrides: Object?, home: "private" | "machine"?, bee: Bee?, options: Object, mcp_tools: {string}, instructions: string}
function M.preferences(profile: Profile): (LaunchPreferences?, string?)
    local provider = profile.provider
    local options: Object = {}
    for name, value in pairs(provider.options or {}) do options[name] = value end
    for _, name in ipairs(M.NAMED_OPTIONS) do options[name] = (provider :: Object)[name] end
    local bee = profile.bee
    local tools: {string} = {}
    for _, item in ipairs(bee.mcp or {}) do
        tools[#tools + 1] = item.tool
    end
    local home: "private" | "machine"? = nil
    if profile.placement and profile.placement.kind == "native" then home = profile.placement.home end
    local overrides = profile.placement and profile.placement.kind == "docker" and profile.placement.overrides or nil
    return {context = profile.context, requestable = profile.requestable, active_traits = profile.active_traits, docker_overrides = overrides, home = home, bee = bee, options = options, mcp_tools = tools,
        instructions = provider.system_prompt_append or ""}, nil
end
function M.agent_preferences(profile: Profile, tool_names: {string}): (LaunchPreferences?, string?)
    if profile.provider.model then return nil, "option model is owned by the host agent model mapping" end
    local selected, err = M.preferences(profile)
    if not selected then return nil, err end
    local admitted: {[string]: boolean} = {}
    for _, name in ipairs(tool_names) do admitted[name] = true end
    for _, name in ipairs(selected.mcp_tools) do
        if not admitted[name] then return nil, "MCP tool " .. name .. " is outside the admitted agent" end
    end
    return selected, nil
end

function M.no_literal_env(profile: Profile): string?
    for name, item in pairs(profile.provider.env or {}) do
        if item.kind ~= "credential" then return "Proposed profile provider.env." .. name .. " must use a credential reference, not a literal value" end
    end
    return nil
end

function M.decode(value: unknown): (Request?, string?)
    local object = bounds.object(value)
    if not object then return nil, "request must be an object" end
    local operation = bounds.member(object.operation, {"get", "list", "put", "propose", "remove", "reset_home"})
    if not operation then return nil, "unknown profile operation" end
    local fields: {string}
    if operation == "get" then fields = {"operation", "workspace_id", "profile_id"}
    elseif operation == "list" then fields = {"operation", "workspace_id", "after_key", "expected_cursor", "limit", "definition_ref", "query", "sort"}
    elseif operation == "put" then fields = {"operation", "workspace_id", "profile_id", "expected_revision", "idempotency_key", "profile", "approval_id"}
    elseif operation == "propose" then fields = {"operation", "workspace_id", "profile_id", "expected_revision", "idempotency_key", "profile"}
    elseif operation == "remove" or operation == "reset_home" then fields = {"operation", "workspace_id", "profile_id", "expected_revision", "idempotency_key"}
    else return nil, "unknown profile operation" end
    local extra = bounds.fields(object, fields)
    if extra then return nil, extra end
    local workspace = bounds.id(object.workspace_id)
    if not workspace then return nil, "workspace_id must be an identifier" end
    local request: Request = {operation = operation, workspace_id = workspace, profile_id = "", expected_revision = 0, idempotency_key = "", after_key = "", limit = 32}
    if operation == "list" then
        request.definition_ref = bounds.id(object.definition_ref)
        if object.definition_ref ~= nil and not request.definition_ref then return nil, "definition_ref must be an identifier" end
        request.query = bounds.line(object.query, 80)
        if object.query ~= nil and not request.query then return nil, "query must be bounded text" end
        request.sort = object.sort == nil and "name" or bounds.member(object.sort, {"name", "driver"})
        if not request.sort then return nil, "sort must be name or driver" end
        local after_key = object.after_key == nil and "" or object.after_key
        if after_key ~= "" and not bounds.id(after_key) then return nil, "after_key must be an identifier" end
        local cursor = bounds.count(object.expected_cursor)
        local limit = bounds.count(object.limit == nil and 32 or object.limit)
        if object.expected_cursor ~= nil and not cursor then return nil, "expected_cursor must be a nonnegative safe integer" end
        if after_key ~= "" and not cursor then return nil, "continuation requires expected_cursor" end
        if not limit or limit < 1 or limit > 64 then return nil, "limit must be between 1 and 64" end
        request.after_key = after_key
        request.expected_cursor = cursor
        request.limit = limit
        return request, nil
    end
    local id = bounds.id(object.profile_id)
    if not id then return nil, "profile_id must be an identifier" end
    request.profile_id = id
    if operation == "get" then return request, nil end
    local revision = bounds.count(object.expected_revision)
    local key = bounds.id(object.idempotency_key)
    if not revision then return nil, "expected_revision must be a nonnegative safe integer" end
    if not key then return nil, "idempotency_key must be an identifier" end
    request.expected_revision = revision
    request.idempotency_key = key
    if operation == "put" or operation == "propose" then
        local profile, profile_error = M.profile(object.profile)
        if not profile then return nil, profile_error end
        if operation == "put" and object.approval_id ~= nil then
            local approval_id = bounds.id(object.approval_id)
            if not approval_id then return nil, "approval_id must be an identifier" end
            request.approval_id = approval_id
        end
        if operation == "propose" or request.approval_id ~= nil then
            if revision ~= 0 then return nil, "only a new saved profile (expected_revision 0) can be proposed or saved from a proposal" end
            local env_error = M.no_literal_env(profile)
            if env_error then return nil, env_error end
        end
        request.profile = profile
    end
    return request, nil
end
return M
