-- MIT. Pure saved-agent profile editing for the Agent form: a draft is the
-- profile itself beside what the host lets a person choose. It owns no
-- persistence, registry, process, endpoint or permission behavior.
local bounds = require("bounds")
local preferences = require("preferences")
local protocol = require("protocol")
local gateway_surface = require("gateway_surface")
local mcp = require("mcp")
local json = require("json")
local canonical = require("canonical")
local M = {}
M.MAX_INSTRUCTIONS_BYTES = preferences.MAX_INSTRUCTIONS_BYTES
M.NATIVE = "bee.placement.profiles:native"

type Object = {[string]: unknown}
type Scalar = string | number | boolean
type Profile = protocol.Profile
type Option = {kind: "enum", values: {Scalar}} | {kind: "text", max_bytes: integer} | {kind: "declared"}
-- workdir and thread: whether the launch admits choosing a folder and a
-- thread, as its definition and launch policy allow the override.
-- consent: each tool this launch offers only through the person, by the
-- trait the profile must hold active or requestable for the tool to reach
-- the agent.
type Allowed = {options: {[string]: Option}, mcp_tools: {string}, instructions: boolean, workdir: boolean, thread: boolean,
    placements: {string}, host_home: boolean, consent: {[string]: string}}
type Draft = {role: string?, account: string?, worktree: string?, context: protocol.Context?, active_traits: {string}?, requestable: {string}?, schema_revision: string, definition_ref: string, driver_binding_ref: string, name: string,
    provider: protocol.Provider, bee: protocol.Bee, placement: protocol.Placement?,
    workdir: protocol.Workdir?, thread: protocol.Thread?, agent_ref: string?, owner_component_revision: integer?, spec_digest: string?,
    _allowed: Allowed}
type OptionRow = {name: string, kind: "enum" | "text" | "declared", max_bytes: integer?, value: unknown}
-- needs: the trait a selected consent tool waits for while it is off.
type ToolRow = {name: string, title: string, selected: boolean, needs: string?, scope: string?}

-- allowed is the host's choice of what the draft may hold; its options are
-- checked by the same rules the launch applies.
local function allowed_of(raw: Object): (Allowed?, string?)
    local tools, tools_error = bounds.ids(raw.mcp_tools or {}, true)
    if not tools then return nil, tools_error end
    local declared, declared_error = preferences.decode_profile_restrictions(preferences.restriction_paths(raw.options))
    if not declared then return nil, declared_error end
    local options: {[string]: Option} = {}
    for name in pairs(bounds.object(raw.options) or {}) do options[name] = assert(declared[preferences.path(name)]) :: Option end
    local consent: {[string]: string} = {}
    for tool, trait in pairs(bounds.object(raw.consent) or {}) do
        if not bounds.id(trait) or not bounds.member(tool, tools) then return nil, "consent maps allowed tools to traits" end
        consent[tool] = tostring(trait)
    end
    return {options = options, mcp_tools = tools, instructions = raw.instructions == true, workdir = raw.workdir == true,
        thread = raw.thread == true, placements = bounds.ids(raw.placements or {}, true) or {}, host_home = raw.host_home == true, consent = consent}, nil
end

local function record(draft: Draft): Object
    local raw: Object = {}
    for key, value in pairs(draft) do if key ~= "_allowed" then raw[key] = value end end
    return raw
end
local function copied(value: unknown): Object
    local result: Object = {}
    for key, item in pairs(bounds.object(value) or {}) do result[key] = item end
    return result
end
local function held(profile: Profile, trait: string): boolean
    return bounds.member(trait, profile.active_traits or {}) ~= nil or bounds.member(trait, profile.requestable or {}) ~= nil
end
local function chosen_tools(bee: protocol.Bee): {string}
    local tools: {string} = {}
    for _, item in ipairs(bee.mcp or {}) do tools[#tools + 1] = item.tool end
    return tools
end
function M.without(ids: {string}?, removed: string): {string}
    local kept: {string} = {}
    for _, id in ipairs(ids or {}) do if id ~= removed then kept[#kept + 1] = id end end
    return kept
end
function M.placement_ref(profile: Profile): string?
    local placement = profile.placement
    if not placement then return nil end
    if placement.kind == "native" then return M.NATIVE end
    return placement.profile_ref
end
-- admits reports why the host's choices refuse a provider's options, tools or
-- instructions.
local function admits(allowed: Allowed, profile: Profile): string?
    local _, err = preferences.apply({profile_restrictions = preferences.restriction_paths(allowed.options), gateway_tools = allowed.mcp_tools,
        profile_instructions = allowed.instructions, prepare_options = {}}, protocol.preferences(profile) or {})
    return err
end

function M.snapshot(draft: Draft): (Profile?, string?)
    return protocol.profile(record(draft))
end

-- result is the profile a draft holds once it is whole: valid by itself and
-- inside everything the host allows.
function M.result(draft: Draft): (Profile?, string?)
    local profile, profile_error = M.snapshot(draft)
    if not profile then return nil, profile_error end
    local allowed = draft._allowed
    for _, tool in ipairs(chosen_tools(profile.bee)) do
        local trait = allowed.consent[tool]
        if trait and not held(profile, trait) then return nil, tool .. " reaches the agent only through " .. trait .. "; set that trait to active or requestable, or clear the tool" end
    end
    local traits: {string} = {}
    for _, ids in ipairs({profile.active_traits or {}, profile.requestable or {}}) do for _, id in ipairs(ids) do traits[#traits + 1] = id end end
    local unbacked = gateway_surface.unbacked(allowed.consent, traits, chosen_tools(profile.bee))
    if unbacked then return nil, unbacked end
    local placement = M.placement_ref(profile)
    if placement and not bounds.member(placement, allowed.placements) then return nil, "this launch does not admit that placement profile" end
    if profile.placement and profile.placement.kind == "native" and profile.placement.home == "machine" and not allowed.host_home then return nil, "Machine home is not admitted by this host" end
    if profile.workdir and not allowed.workdir then return nil, "this launch does not allow choosing a folder" end
    if profile.thread and not allowed.thread then return nil, "this launch does not allow choosing a thread" end
    local refused = admits(allowed, profile)
    if refused then return nil, refused end
    return profile, nil
end

function M.edit(profile: Profile, allowed: Object): (Draft?, string?)
    local admitted, allowed_error = allowed_of(allowed)
    if not admitted then return nil, allowed_error end
    local decoded, profile_error = protocol.profile(profile)
    if not decoded then return nil, profile_error end
    local draft = copied(decoded)
    draft._allowed = admitted
    return draft :: Draft, nil
end

function M.new(profile: Profile, allowed: Object): (Draft?, string?)
    local draft, err = M.edit(profile, allowed)
    if not draft then return nil, err end
    local checked, checked_error = M.result(draft)
    if not checked then return nil, checked_error end
    return draft, nil
end

-- set writes one field of the profile once its value is valid; nil and blank
-- text clear it.
function M.set(draft: Draft, id: string, value: unknown): (boolean, string?)
    local text = id ~= "name" and type(value) == "string" and (value:match("^%s*(.-)%s*$") or "") or value
    local decoded: unknown = nil
    if text ~= nil and text ~= "" then
        if id == "workdir" and not draft._allowed.workdir then return false, "this launch does not allow choosing a folder" end
        if id == "thread" and not draft._allowed.thread then return false, "this launch does not allow choosing a thread" end
        local err: string? = nil
        decoded, err = protocol.field(id).decode(text)
        if err then return false, err end
    elseif id == "name" then return false, "name must contain 1 to " .. tostring(protocol.MAX_NAME_BYTES) .. " printable bytes" end
    (draft :: Object)[id] = decoded
    return true, nil
end
function M.set_context(draft: Draft, rows: {{key: string, value: string}}): (boolean, string?)
    local values: Object = {}
    for _, row in ipairs(rows) do
        if row.key ~= "" then
            if values[row.key] ~= nil then return false, "Duplicate context key " .. row.key end
            local decoded, err = json.decode(row.value)
            if err or decoded == nil then decoded = row.value end
            values[row.key] = decoded
        elseif row.value ~= "" then return false, "Context value needs a key" end
    end
    return M.set(draft, "context", values)
end
function M.cycle_home(draft: Draft): (boolean, string?)
    local placement = draft.placement
    if placement and placement.kind ~= "native" then return false, "Home selection requires native placement" end
    if not draft._allowed.host_home then
        if placement then draft.placement = nil else draft.placement = {kind = "native", home = "private"} end
        return true, nil
    end
    draft.placement = {kind = "native", home = placement and placement.home == "machine" and "private" or "machine"}
    return true, nil
end
function M.cycle_placement(draft: Draft, delta: integer): (boolean, string?)
    local choices = draft._allowed.placements
    if #choices == 0 then return false, "this launch admits no placement choices" end
    -- A profile without a placement runs, and is shown, as native.
    local current = M.placement_ref(draft) or M.NATIVE
    local selected = 0
    for index, choice in ipairs(choices) do if choice == current then selected = index end end
    local ref = choices[math.floor(((selected + delta - 1) % #choices) + 1)]
    if ref == M.NATIVE then draft.placement = {kind = "native", home = "private"}
    else draft.placement = {kind = "docker", profile_ref = ref} end
    return true, nil
end
-- cycle_trait moves a trait from off to active to requestable to off.
function M.cycle_trait(draft: Draft, id: string): (boolean, string?)
    local active, requestable = draft.active_traits or {}, draft.requestable or {}
    if bounds.member(id, active) then
        if not bounds.member(id, requestable) then
            if #requestable >= 16 then return false, "At most 16 requestable traits" end
            requestable[#requestable + 1] = id
        end
        draft.active_traits, draft.requestable = M.without(active, id), requestable
        return true, nil
    elseif bounds.member(id, requestable) then
        draft.requestable = M.without(requestable, id)
        return true, nil
    end
    local unbacked = gateway_surface.unbacked(draft._allowed.consent, {id}, chosen_tools(draft.bee))
    if unbacked then return false, unbacked end
    if #active >= 16 then return false, "At most 16 active traits" end
    active[#active + 1] = id
    draft.active_traits = active
    return true, nil
end

function M.set_guidance(draft: Draft, value: unknown): (boolean, string?)
    local provider = copied(draft.provider)
    provider.system_prompt_append = value
    local decoded, err = protocol.provider(provider)
    if not decoded then return false, err end
    if not draft._allowed.instructions and value ~= "" then return false, "this launch takes no instructions" end
    draft.provider = decoded
    return true, nil
end

-- option reads one provider option where the profile keeps it.
function M.option(provider: protocol.Provider, name: string): unknown
    if bounds.member(name, protocol.NAMED_OPTIONS) then return (provider :: Object)[name] end
    return (provider.options or {})[name]
end
local function set_option(draft: Draft, name: string, value: unknown): (boolean, string?)
    local raw = copied(draft.provider)
    if bounds.member(name, protocol.NAMED_OPTIONS) then raw[name] = value
    else
        local options = copied(raw.options)
        options[name] = value
        raw.options = options
    end
    local provider, err = protocol.provider(raw)
    if not provider then return false, err end
    local candidate = record(draft)
    candidate.provider = provider
    local checked, checked_error = protocol.profile(candidate)
    if not checked then return false, checked_error end
    draft.provider = provider
    return true, nil
end
-- set_text_option takes a text option's text or a declared option's JSON.
function M.set_text_option(draft: Draft, name: string, value: unknown): (boolean, string?)
    local declared = draft._allowed.options[name]
    if not declared then return false, "option " .. name .. " is not allowed by the host" end
    if declared.kind == "enum" then return false, "option " .. name .. " is an enum" end
    if value == nil or value == "" then return set_option(draft, name, nil) end
    if declared.kind == "text" then
        local text = bounds.line(value, declared.max_bytes)
        if not text or text:find("%c") then return false, "option " .. name .. " must contain 1 to " .. tostring(declared.max_bytes) .. " printable bytes" end
        return set_option(draft, name, text)
    end
    local text = bounds.text(value, 8192)
    local decoded, err = json.decode(text or "")
    if not text or err or decoded == nil then return false, "option " .. name .. " requires bounded JSON" end
    return set_option(draft, name, decoded)
end
function M.cycle_option(draft: Draft, name: string, direction: integer?): (boolean, string?)
    local declared = draft._allowed.options[name]
    if not declared then return false, "option " .. name .. " is not allowed by the host" end
    if declared.kind ~= "enum" then return false, "option " .. name .. " is a text value" end
    local step = direction or 1
    local selected = M.option(draft.provider, name)
    -- An unset option enters at the end it is cycled from.
    local index = step < 0 and 1 or 0
    for position, value in ipairs(declared.values) do if value == selected then index = position end end
    return set_option(draft, name, declared.values[((index - 1 + step) % #declared.values) + 1])
end

function M.set_tool_scope(draft: Draft, tool: string, value: string): (boolean, string?)
    local scope, decode_error = json.decode(value)
    if decode_error then return false, "MCP scope requires JSON" end
    local bee = copied(draft.bee)
    local items: {Object} = {}
    local selected = false
    for _, item in ipairs(draft.bee.mcp or {}) do
        items[#items + 1] = {tool = item.tool, scope = item.tool == tool and scope or item.scope}
        if item.tool == tool then selected = true end
    end
    if not selected then return false, "Select the MCP tool before editing its scope" end
    bee.mcp = items
    return M.set(draft, "bee", bee)
end
function M.toggle_tool(draft: Draft, tool: string): (boolean, string?)
    local consent = draft._allowed.consent
    if not bounds.member(tool, draft._allowed.mcp_tools) then return false, "MCP tool is not allowed by the host" end
    local trait = consent[tool]
    local items = draft.bee.mcp or {}
    for index, item in ipairs(items) do
        if item.tool == tool then
            table.remove(items, index)
            draft.bee.mcp = items
            -- Clearing the last tool behind a consent trait clears the trait.
            if trait and gateway_surface.unbacked(consent, {trait}, chosen_tools(draft.bee)) then
                draft.active_traits, draft.requestable = M.without(draft.active_traits, trait), M.without(draft.requestable, trait)
            end
            return true, nil
        end
    end
    -- A consent tool is chosen together with its trait, as requestable access.
    if trait and not held(draft, trait) then
        local requestable = draft.requestable or {}
        if #requestable >= 16 then return false, "At most 16 requestable traits" end
        requestable[#requestable + 1] = trait
        draft.requestable = requestable
    end
    items[#items + 1] = {tool = tool, scope = {}}
    draft.bee.mcp = items
    return true, nil
end

function M.options(draft: Draft): {OptionRow}
    local rows: {OptionRow} = {}
    for name, declared in pairs(draft._allowed.options) do
        rows[#rows + 1] = {name = name, kind = declared.kind, max_bytes = declared.kind == "text" and declared.max_bytes or nil, value = M.option(draft.provider, name)}
    end
    table.sort(rows, function(left: {name: string}, right: {name: string}): boolean return left.name < right.name end)
    return rows
end
function M.tools(draft: Draft): {ToolRow}
    local scopes: {[string]: string} = {}
    for _, item in ipairs(draft.bee.mcp or {}) do scopes[item.tool] = canonical.encode(item.scope) or "{}" end
    local rows: {ToolRow} = {}
    for _, tool in ipairs(draft._allowed.mcp_tools) do
        local declared, trait = mcp.tool(tool), draft._allowed.consent[tool]
        rows[#rows + 1] = {name = tool, title = declared and declared.title or tool, selected = scopes[tool] ~= nil, scope = scopes[tool],
            needs = scopes[tool] and trait and not held(draft, trait) and trait or nil}
    end
    table.sort(rows, function(left: ToolRow, right: ToolRow): boolean return left.name < right.name end)
    return rows
end

return M
