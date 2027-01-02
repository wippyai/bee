-- MIT. Inbox review lines: proposal payload lines, install permissions and the
-- install card.
local json = require("json")
local bounds = require("bounds")
local titles = require("titles")
local glyphs = require("glyphs")
local wire = require("wire")
local text_values = require("text_values")
local broad_authority = require("broad")
local own_data = require("own_data")
local M = {}
M.MAX_PAYLOAD_LINES = 24
type Object = wire.Object
type ApprovalView = wire.ApprovalView
-- Payload as bounded key/value lines in key order, uninterpreted.
function M.payload_lines(value: unknown): {string}
    local view = wire.decode_view(value)
    if not view then return {} end
    local lines: {string} = {}
    local payload = view.proposal.payload
    local keys: {string} = {}
    for key in pairs(payload) do if key ~= "broad" and key ~= "databases" and key ~= "project_config" and key ~= "project_config_changes" then keys[#keys + 1] = tostring(key) end end
    table.sort(keys)
    for _, key in ipairs(keys) do
        if #lines >= M.MAX_PAYLOAD_LINES then break end
        local item = payload[key]
        local shown: string
        if type(item) == "table" then
            local encoded = json.encode(item)
            shown = encoded and tostring(encoded) or "{…}"
        else
            shown = tostring(item)
        end
        lines[#lines + 1] = wire.text(key, 40) .. ": " .. wire.text(shown, wire.LINE_LIMIT)
    end
    return lines
end
local MAX_REVIEW_ITEMS = 128
type Review = {databases: {own_data.Item}, broad: {broad_authority.Item}, capabilities: {string}, changes: {string}, migrations: {Object}, replaces: {string}}

local function review_strings(raw: unknown, label: string): ({string}?, string?)
    local result: {string} = {}
    if raw == nil then return result, nil end
    local rows, rows_error = bounds.array(raw, MAX_REVIEW_ITEMS, label)
    if not rows then return nil, rows_error end
    for index, row in ipairs(rows) do
        if type(row) ~= "string" then return nil, label .. " item " .. tostring(index) .. " must be text" end
        result[index] = row
    end
    return result, nil
end

local function review_migrations(raw: unknown): ({Object}?, string?)
    local result: {Object} = {}
    if raw == nil then return result, nil end
    local rows, rows_error = bounds.array(raw, MAX_REVIEW_ITEMS, "migrations")
    if not rows then return nil, rows_error end
    for index, row in ipairs(rows) do
        local migration = bounds.object(row)
        if not migration then return nil, "migrations item " .. tostring(index) .. " must be an object" end
        result[index] = migration
    end
    return result, nil
end

-- The install lists, decoded once; a malformed list renders an error.
local function review(payload: Object): (Review?, string?)
    local broad, broad_error = broad_authority.items(payload.broad)
    if not broad then return nil, broad_error end
    local databases, databases_error = own_data.items(payload.databases)
    if not databases then return nil, databases_error end
    local capabilities, capabilities_error = review_strings(payload.resolved_capabilities, "resolved_capabilities")
    if not capabilities then return nil, capabilities_error end
    local changes, changes_error = review_strings(payload.permission_changes, "permission_changes")
    if not changes then return nil, changes_error end
    local migrations, migrations_error = review_migrations(payload.migrations)
    if not migrations then return nil, migrations_error end
    local replaces, replaces_error = review_strings(payload.replaces, "replaces")
    if not replaces then return nil, replaces_error end
    return {databases = databases, broad = broad, capabilities = capabilities, changes = changes, migrations = migrations, replaces = replaces}, nil
end

local BROAD = "Broad authority you approve"
-- A statement about part of a list stays indented.
local function fact(text: string): string
    local indent = text:match("^ *")
    return indent .. (indent == "" and glyphs.capability .. " " or "  ") .. wire.text(text:sub(#indent + 1), broad_authority.MAX_BYTES)
end
-- Where lines show: list row (facts only), card or details (every part).
type Place = "row" | "card" | "details"
local FOLDER_TRUST = "bee.harness.profiles:folder_trust"
-- A card line; a quoted one is a line of a file and stays marked where it wraps.
type ConfigRow = {text: string, quoted: boolean}
-- The folder's own agent configuration a folder trust approval activates, whole,
-- or nil when the request carries none.
function M.folder_config(value: unknown): {ConfigRow}?
    local view = wire.decode_view(value)
    if not view or view.proposal.ref ~= FOLDER_TRUST then return nil end
    local payload = view.proposal.payload
    if payload.project_config == nil and payload.project_config_changes == nil then return nil end
    local files = bounds.array(payload.project_config == nil and {} or payload.project_config, 64)
    local changes = bounds.array(payload.project_config_changes == nil and {} or payload.project_config_changes, 64)
    local rows: {ConfigRow} = {}
    local function say(line: string) rows[#rows + 1] = {text = line, quoted = false} end
    if not files or not changes then
        say("Review unavailable: the folder's agent configuration is malformed. Deny this request.")
        return rows
    end
    if #changes > 0 then
        local named: {string} = {}
        for _, raw in ipairs(changes) do
            local change = bounds.object(raw)
            named[#named + 1] = text_values.spelled(tostring(change and change.path)) .. " (" .. text_values.spelled(tostring(change and change.change)) .. ")"
        end
        say("Changed since you approved this folder: " .. table.concat(named, ", "))
        say("Approving replaces your earlier approval and stops agents still running under it.")
    end
    if #files == 0 then
        say("The folder now holds no agent configuration of its own.")
        return rows
    end
    say("This folder's own agent configuration becomes active.")
    say("Commands it declares run automatically, with the agent's access.")
    for _, raw in ipairs(files) do
        local file = bounds.object(raw)
        local path, content = file and text_values.spelled(tostring(file.path)), file and file.content
        if not path or type(content) ~= "string" then
            say("Review unavailable: a configuration file is malformed. Deny this request.")
        else
            say("File " .. path .. ":")
            for line in (content:sub(-1) == "\n" and content or content .. "\n"):gmatch("([^\n]*)\n") do
                rows[#rows + 1] = {text = text_values.spelled(line), quoted = true}
            end
            say("End of " .. path)
        end
    end
    say("Bee checks these files each time the agent starts. Scripts those commands call are not checked.")
    say("A change made while the agent runs is checked at its next start.")
    return rows
end
-- The files a folder trust request names, for lists and history.
local function folder_files(payload: Object): {string}
    local lines: {string} = {}
    for _, raw in ipairs(bounds.array(payload.project_config, 64) or {}) do
        local file = bounds.object(raw)
        if file then lines[#lines + 1] = "Folder's agent configuration: " .. wire.text(file.path, wire.LINE_LIMIT) end
    end
    return lines
end
-- Broad authority comes first.
local function broad_lines(broad: {broad_authority.Item}, rest: {string}, place: Place): {string}
    if #broad == 0 then return rest end
    local lines: {string} = {}
    if place ~= "row" then lines[1] = BROAD .. (place == "card" and " · Details names each part" or "") end
    for _, text in ipairs(place == "details" and broad_authority.details(broad) or broad_authority.lines(broad)) do
        lines[#lines + 1] = fact(text)
    end
    for _, line in ipairs(rest) do lines[#lines + 1] = line end
    return lines
end

function M.permission_lines(value: unknown, place: Place): {string}
    local view = wire.decode_view(value)
    if not view then return {} end
    local payload = view.proposal.payload
    if view.proposal.ref == FOLDER_TRUST then return place == "card" and {} or folder_files(payload) end
    local lines: {string} = {}
    local function append(rows: {string}, prefix: string)
        for _, value in ipairs(rows) do
            if #lines >= M.MAX_PAYLOAD_LINES then break end
            lines[#lines + 1] = prefix .. wire.text(value, wire.LINE_LIMIT)
        end
    end
    local shown, review_error = review(payload)
    if not shown then
        lines[#lines + 1] = "Review unavailable: " .. wire.text(review_error, wire.LINE_LIMIT)
        return lines
    end
    append(shown.changes, "Change: ")
    append(shown.capabilities, "Allows: ")
    -- Each migration permanently changes the database, so each is shown.
    for _, row in ipairs(shown.migrations) do
        if #lines >= M.MAX_PAYLOAD_LINES then break end
        lines[#lines + 1] = "Migration: " .. wire.text(row.id, 160) .. " on " .. wire.text(row.target_db, 160)
            .. ", changes the database for good"
    end
    local owned = place == "details" and own_data.details or own_data.lines
    for _, text in ipairs(owned(shown.databases, payload.component, payload.action == "uninstall")) do lines[#lines + 1] = fact(text) end
    -- Broad authority is shown whole, ahead of bounded lines.
    return broad_lines(shown.broad, lines, place)
end
type CardSection = {heading: string, lines: {string}}
-- The install question: what, maker and source, facts once, scope.
type Card = {glyph: string, title: string, maker: string?, sections: {CardSection}, scope: string}

-- A migration's short name.
local function short(id: string): string
    return id:match("([^:]+)$") or id
end

-- This bee or the sharing node's machine.
local function place(owner: string, payload: {[string]: unknown}, machines: {[string]: string}): string
    local source = type(payload.source_node) == "string" and payload.source_node or nil
    if not source or source == owner then return "this bee" end
    return "from " .. (machines[source] or "another machine")
end

local ALLOWANCE_INBOUND = "bee.threads.sessions:allowance"
local ALLOWANCE_OUTBOUND = "bee.threads.sessions:peer_access"
local PROFILE_PROPOSE = "bee.harness.profiles:propose"
local LEVELS: {[string]: string} = {list = "list sessions", message = "message and await sessions", open = "open and control sessions"}

local function sorted_keys(map: Object): {string}
    local keys: {string} = {}
    for key in pairs(map) do keys[#keys + 1] = tostring(key) end
    table.sort(keys)
    return keys
end

local function bullet(text: string): string
    return glyphs.capability .. " " .. wire.text(text, wire.LINE_LIMIT)
end

local function text_list(raw: unknown): string
    local items = bounds.array(raw, 64)
    if not items or #items == 0 then return "none" end
    local parts: {string} = {}
    for _, item in ipairs(items) do parts[#parts + 1] = wire.text(item, 160) end
    return table.concat(parts, ", ")
end

local function profile_card(view: ApprovalView): Card
    local payload = view.proposal.payload
    local profile = bounds.object(payload.profile)
    local provider = profile and bounds.object(profile.provider)
    local bee = profile and bounds.object(profile.bee)
    if not profile or not provider or not bee then
        return {glyph = glyphs.driver, title = "Save new profile", maker = nil,
            sections = {{heading = "Review unavailable", lines = {"Profile proposal payload is incomplete"}}},
            scope = "For this new saved profile in this workspace."}
    end
    local provider_lines: {string} = {
        bullet("Definition: " .. wire.text(profile.definition_ref, 160)),
        bullet("Driver: " .. wire.text(profile.driver_binding_ref, 160)),
        bullet("Model: " .. (provider.model ~= nil and wire.text(provider.model, 160) or "default")),
    }
    if provider.effort ~= nil then provider_lines[#provider_lines + 1] = bullet("Effort: " .. wire.text(provider.effort, 160)) end
    if provider.permission_mode ~= nil then provider_lines[#provider_lines + 1] = bullet("Permission mode: " .. wire.text(provider.permission_mode, 160)) end
    if provider.tool_allow ~= nil then provider_lines[#provider_lines + 1] = bullet("Provider allow: " .. text_list(provider.tool_allow)) end
    if provider.tool_deny ~= nil then provider_lines[#provider_lines + 1] = bullet("Provider deny: " .. text_list(provider.tool_deny)) end
    local options = bounds.object(provider.options)
    if options and next(options) ~= nil then
        provider_lines[#provider_lines + 1] = bullet("Provider options: " .. wire.text(json.encode(options) or "{}", wire.LINE_LIMIT))
    end
    local env = bounds.object(provider.env)
    if env and next(env) ~= nil then
        local refs: {string} = {}
        for _, key in ipairs(sorted_keys(env)) do
            local item = bounds.object(env[key])
            if item and item.kind == "credential" then refs[#refs + 1] = key .. "=credential:" .. wire.text(item.credential_ref, 120) end
        end
        provider_lines[#provider_lines + 1] = bullet("Environment credentials: " .. (#refs > 0 and table.concat(refs, ", ") or "none"))
    end
    if type(provider.system_prompt_append) == "string" and provider.system_prompt_append ~= "" then
        provider_lines[#provider_lines + 1] = bullet("Instructions: " .. wire.text(provider.system_prompt_append, wire.LINE_LIMIT))
    end
    local role_lines: {string} = {
        bullet("Role: " .. (profile.role ~= nil and wire.text(profile.role, 256) or "none")),
    }
    local context = bounds.object(profile.context)
    if context and next(context) ~= nil then
        local entries: {string} = {}
        for _, key in ipairs(sorted_keys(context)) do entries[#entries + 1] = wire.text(key, 128) .. "=" .. wire.text(context[key], 160) end
        role_lines[#role_lines + 1] = bullet("Context: " .. table.concat(entries, ", "))
    else
        role_lines[#role_lines + 1] = bullet("Context: none")
    end
    if profile.agent_ref ~= nil then role_lines[#role_lines + 1] = bullet("Agent ref: " .. wire.text(profile.agent_ref, 160)) end
    local folder_lines: {string} = {}
    local workdir = bounds.object(profile.workdir)
    if workdir then
        local subpath = workdir.path == "" and "." or wire.text(workdir.path, 256)
        folder_lines[#folder_lines + 1] = bullet("Working folder: " .. wire.text(workdir.root_ref, 160) .. ":" .. subpath)
    else
        folder_lines[#folder_lines + 1] = bullet("Working folder: workspace default")
    end
    local placement = bounds.object(profile.placement)
    if placement and placement.kind == "native" then
        folder_lines[#folder_lines + 1] = bullet("Placement: native (" .. wire.text(placement.home, 40) .. " home)")
    elseif placement and placement.kind == "docker" then
        local text = "Placement: docker (" .. wire.text(placement.profile_ref, 160) .. ")"
        local overrides = bounds.object(placement.overrides)
        if overrides and next(overrides) ~= nil then text = text .. " " .. wire.text(json.encode(overrides) or "{}", wire.LINE_LIMIT) end
        folder_lines[#folder_lines + 1] = bullet(text)
    else
        folder_lines[#folder_lines + 1] = bullet("Placement: default")
    end
    local files = bounds.array(bee.files, 64) or {}
    if #files == 0 then
        folder_lines[#folder_lines + 1] = bullet("Folder grants: none")
    else
        for _, raw_file in ipairs(files) do
            local file = bounds.object(raw_file)
            if file then
                local subpath = file.subpath == "" and "." or wire.text(file.subpath, 256)
                folder_lines[#folder_lines + 1] = bullet("Folder grant: " .. wire.text(file.access, 16) .. " " .. wire.text(file.workspace_id, 120) .. "/" .. wire.text(file.resource, 120) .. ":" .. subpath)
            end
        end
    end
    local mcp_items = bounds.array(bee.mcp, 64) or {}
    local mcp_parts: {string} = {}
    for _, raw_item in ipairs(mcp_items) do
        local item = bounds.object(raw_item)
        if item then
            local scope = bounds.object(item.scope)
            local suffix = scope and next(scope) ~= nil and (" " .. wire.text(json.encode(scope) or "{}", 200)) or ""
            mcp_parts[#mcp_parts + 1] = wire.text(item.tool, 80) .. suffix
        end
    end
    local ws_parts: {string} = {}
    for _, raw_ws in ipairs(bounds.array(bee.workspaces, 64) or {}) do
        local ws = bounds.object(raw_ws)
        if ws then ws_parts[#ws_parts + 1] = wire.text(ws.workspace_id, 120) .. " (" .. text_list(ws.operations) .. ")" end
    end
    local privilege_lines: {string} = {
        bullet("MCP tools: " .. (#mcp_parts > 0 and table.concat(mcp_parts, "; ") or "none")),
        bullet("Workspace access: " .. (#ws_parts > 0 and table.concat(ws_parts, "; ") or "current workspace only")),
        bullet("Permission answers: " .. (bee.permission_answers ~= nil and wire.text(bee.permission_answers, 40) or "default")),
        bullet("Active traits: " .. text_list(profile.active_traits)),
        bullet("Requestable traits: " .. text_list(profile.requestable)),
    }
    if bee.credential_refs ~= nil then privilege_lines[#privilege_lines + 1] = bullet("Credential refs: " .. text_list(bee.credential_refs)) end
    if bee.approval_leases ~= nil then privilege_lines[#privilege_lines + 1] = bullet("Approval leases: " .. text_list(bee.approval_leases)) end
    return {
        glyph = glyphs.driver,
        title = "Save new profile " .. wire.text(profile.name, 80),
        maker = wire.text(payload.profile_id, 160) .. " · new profile (revision 0)",
        sections = {
            {heading = "Provider and model", lines = provider_lines},
            {heading = "Role and context", lines = role_lines},
            {heading = "Folder access", lines = folder_lines},
            {heading = "Requested privileges", lines = privilege_lines},
        },
        scope = "Saves this exact new profile once in workspace " .. wire.text(view.workspace_id, 160) .. ".",
    }
end

-- Words a hive session allowance by the peer's machine; nil for others.
function M.allowance_text(value: unknown, machines: {[string]: string}): string?
    local view = wire.decode_view(value)
    if not view or view.policy ~= "hive-session-agents" then return nil end
    return M.access_text(view.proposal, view.request_kind == "question", machines)
end
-- A folder an agent holds.
function M.folder_text(grant: {domain: string, scope: {[string]: unknown}, metadata: {[string]: unknown}}): string?
    local folder = grant.domain == "attempt" and bounds.object(grant.scope.parameters) or nil
    if not folder or type(folder.directory) ~= "string" then return nil end
    local path = folder.directory .. (type(folder.subpath) == "string" and folder.subpath ~= "" and "/" .. folder.subpath or "")
    return wire.text(titles.clean(tostring(grant.metadata.title)), 80) .. (folder.access == "write" and " works in " or " reads ") .. wire.text(path, 200)
end
-- Access a session allowance asks or grants.
function M.access_text(raw: unknown, asking: boolean, machines: {[string]: string}): string?
    local proposal = bounds.object(raw)
    local payload = proposal and bounds.object(proposal.payload)
    local ref = proposal and proposal.ref
    if not payload or (ref ~= ALLOWANCE_INBOUND and ref ~= ALLOWANCE_OUTBOUND) then return nil end
    local peer = type(payload.peer) == "string" and payload.peer or ""
    local machine = wire.text(machines[peer] or "another machine", 160)
    local level = type(payload.scope) == "string" and LEVELS[payload.scope] or nil
    if ref == ALLOWANCE_INBOUND then
        if asking then return "Allow agents from " .. machine .. " to use sessions here?" end
        return "Allow agents from " .. machine .. " to " .. (level or "use sessions here")
    end
    local agent = type(payload.agent) == "string" and wire.text(titles.clean(payload.agent), 160) or "An agent"
    if asking then return agent .. " asks to " .. (level or "use sessions") .. " on " .. machine end
    return "Allow this agent to " .. (level or "use sessions") .. " on " .. machine
end

-- Card lines of an install question, or nil. The second-grant heading marks what an upgrade
-- adds to the held grant.
function M.card(value: unknown, machines: {[string]: string}): Card?
    local view = wire.decode_view(value)
    if not view then return nil end
    local allowance = M.allowance_text(value, machines)
    if allowance then
        return {glyph = glyphs.app, title = allowance, maker = nil, sections = {},
            scope = "Choose what they may do and for how long. You can revoke in Agents."}
    end
    if view.proposal.ref == PROFILE_PROPOSE then return profile_card(view) end
    if view.proposal.ref ~= "bee.gov:establish-overlay" then return nil end
    local payload = view.proposal.payload
    if payload.title == nil and payload.source_workspace == nil then return nil end
    local name = wire.text(payload.title or payload.source_workspace, 80)
    local kind = payload.subject == "driver"
    local self_edit = payload.subject == "self_edit"
    local title = (self_edit and "Change Bee's " or ("Install " .. (kind and "driver " or ""))) .. name .. " " .. wire.text(payload.version, 40)
    local made = type(payload.maker) == "string" and payload.maker ~= "" and wire.text(payload.maker, 160) or nil
    local maker = made and (made .. " · " .. place(view.owner_node, payload, machines)) or place(view.owner_node, payload, machines)
    local sections: {CardSection} = {}
    local can: {string} = {}
    local shown, review_error = review(payload)
    if not shown then
        return {glyph = kind and glyphs.driver or glyphs.app, title = title, maker = maker,
            sections = {{heading = "Review unavailable", lines = {wire.text(review_error, wire.LINE_LIMIT)}}},
            scope = "For this version in this workspace."}
    end
    if #shown.broad > 0 then
        local statements: {string} = {}
        for _, text in ipairs(broad_authority.lines(shown.broad)) do statements[#statements + 1] = glyphs.capability .. " " .. wire.text(text, broad_authority.MAX_BYTES) end
        sections[1] = {heading = BROAD, lines = statements}
    end
    for _, raw in ipairs(shown.capabilities) do can[#can + 1] = glyphs.capability .. " " .. wire.text(raw, wire.LINE_LIMIT) end
    if self_edit then
        local replaced: {string} = {}
        for _, id in ipairs(shown.replaces) do replaced[#replaced + 1] = glyphs.capability .. " " .. wire.text(id, wire.LINE_LIMIT) end
        local more = bounds.count(payload.replaces_more)
        if more and more > 0 then replaced[#replaced + 1] = glyphs.capability .. " and " .. tostring(more) .. " more" end
        -- An unnamed entry may be a shell entry reading raw failure causes.
        local shell = more ~= nil and more > 0
        for _, id in ipairs(shown.replaces) do
            if id:sub(1, 10) == "bee.shell:" or id:sub(1, 10) == "bee.shell." then shell = true end
        end
        if shell then
            replaced[#replaced + 1] = "The shell can read the raw text of failures kept on this node, so this change can too."
        end
        sections[#sections + 1] = {heading = "It replaces part of Bee", lines = replaced}
        if #can > 0 then sections[#sections + 1] = {heading = "It can", lines = can} end
    else
        if #can == 0 then can[1] = glyphs.capability .. " nothing beyond its own screen" end
        sections[#sections + 1] = {heading = "It can", lines = can}
    end
    local data: {string} = {}
    local databases: {string} = {}
    local named: {[string]: {string}} = {}
    for _, row in ipairs(shown.migrations) do
        local target = wire.text(row.target_db, 80)
        if not named[target] then named[target] = {}; databases[#databases + 1] = target end
        named[target][#named[target] + 1] = short(wire.text(row.id, 160))
    end
    for _, target in ipairs(databases) do
        data[#data + 1] = glyphs.capability .. " changes the \"" .. target .. "\" database ("
            .. table.concat(named[target], ", ") .. ") — this stays after removal"
    end
    if #data > 0 then sections[#sections + 1] = {heading = "It changes your data", lines = data} end
    if payload.grant_predecessor_digest ~= nil then
        local now: {string} = {}
        for _, raw in ipairs(shown.changes) do
            local line = wire.text(raw, wire.LINE_LIMIT)
            now[#now + 1] = glyphs.capability .. " " .. (line:gsub("^added: ", ""))
        end
        if #now > 0 then sections[#sections + 1] = {heading = "Now also", lines = now} end
    end
    return {glyph = kind and glyphs.driver or glyphs.app, title = title, maker = maker, sections = sections,
        scope = "For this version in this workspace."}
end

return M
