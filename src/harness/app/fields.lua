-- MIT. The rows an Agent profile form shows, in one ordered list. A row
-- names what it edits, what it shows and how its value reaches the draft; the
-- form draws, edits and saves every row the same way.
local forms = require("forms")
local editor = require("editor")
local protocol = require("protocol")
local controls = require("controls")
local text_forms = require("text_forms")
local bounds = require("bounds")
local canonical = require("canonical")
local M = {}
local AGY = "bee.drivers.agy.binding:binding"
local BASIC_OPTIONS = {"model", "model_provider", "effort"}
local GROUPS = {"model/provider", "behavior", "access/trust", "tools/integrations", "advanced"}
local DOCKER = {{name = "memory_bytes", label = "Docker memory (bytes)"},
    {name = "cpu_millicpus", label = "Docker CPU (millicpus)"}, {name = "pids", label = "Docker process limit"}}
type Object = {[string]: unknown}
type Driver = {definition_ref: string, title: string}
-- text and prompt hold what the person typed into a row and into the system
-- prompt and has not saved; structured holds the declared options as they are
-- being built, and offered which of them the form has shown.
type State = {form: forms.Form, text: {[string]: text_forms.TextField}, prompt: text_forms.TextArea?, offered: {[string]: boolean}, structured: Object, errors: {[string]: string},
    context: {{key: string, value: string}}, thread_titles: {[string]: string}, drivers: {Driver}, driver_choice: Driver?, advanced: boolean}
-- value is what a text row starts from and shown what it shows instead of an
-- empty value. write takes the typed value into the draft on save, edit as it
-- is typed, enter when Enter ends it. press changes a choice.
type Row = {id: string, kind: "text" | "choice" | "open" | "info", label: string, value: string, shown: string?, note: string?, limit: integer,
    basic: boolean, secret: boolean, lines: boolean, write: ((value: string) -> string?)?, edit: ((value: string) -> string?)?,
    enter: ((value: string) -> string?)?, press: ((direction: integer) -> string?)?}

local function refusal(ok: boolean, err: string?): string?
    return not ok and (err or "This choice is unavailable") or nil
end
local function short_id(id: string): string return #id > 12 and id:sub(1, 8) or id end
local function session_level(operations: {string}): string
    local level = "list sessions"
    for _, operation in ipairs(operations) do
        local method = operation:match("([^.:]+)$")
        if bounds.member(method, {"open", "run", "cancel", "close", "remove"}) then return "open and control sessions" end
        if bounds.member(method, {"send", "await", "join"}) then level = "message and await" end
    end
    return level
end
local function ticked(on: boolean): string return on and "[x] " or "[ ] " end
-- toggled is refs with one reference switched on or off.
local function toggled(refs: {string}, ref: string): {string}
    local kept = editor.without(refs, ref)
    if #kept == #refs then kept[#kept + 1] = ref end
    return kept
end
-- limit_docker sets one Docker limit; an empty value inherits the default
-- and every other saved Docker request stays.
local function limit_docker(draft: editor.Draft, name: string, label: string, text: string): string?
    local placement = draft.placement
    if not placement or placement.kind ~= "docker" then return nil end
    local value = tonumber(text)
    if text ~= "" and (not value or value <= 0 or value > 9007199254740991 or value ~= math.floor(value)) then return label .. " must be a positive whole number" end
    local overrides = placement.overrides or {}
    local limits = bounds.object(overrides.limits) or {}
    limits[name] = value
    overrides.limits = next(limits) and limits or nil
    placement.overrides = next(overrides) and overrides or nil
    return nil
end

-- adopt shows a form read again after its draft's runtime changed; what the
-- person already built or typed stays.
function M.adopt(state: State, form: forms.Form)
    state.form = form
    for name, allowed in pairs(form.draft._allowed.options) do
        if allowed.kind == "declared" and not state.offered[name] then
            state.offered[name], state.structured[name] = true, editor.option(form.draft.provider, name)
        end
    end
end
function M.new(form: forms.Form, drivers: {Driver}?): State
    local state: State = {form = form, text = {}, offered = {}, structured = {}, errors = {}, context = {}, thread_titles = {}, drivers = drivers or {}, advanced = false}
    M.adopt(state, form)
    local keys: {string} = {}
    for key in pairs(form.draft.context or {}) do keys[#keys + 1] = key end
    table.sort(keys)
    for _, key in ipairs(keys) do state.context[#state.context + 1] = {key = key, value = canonical.encode((form.draft.context or {})[key]) or ""} end
    return state
end
-- rebuilt forgets the text typed into rows that a structural change replaced.
local function rebuilt(state: State)
    for id in pairs(state.text) do if id:sub(1, 11) == "structured." then state.text[id] = nil end end
    state.errors = {}
end

function M.rows(state: State): {Row}
    local form, draft = state.form, state.form.draft
    local rows: {Row} = {}
    local function add(row: Row): Row rows[#rows + 1] = row; return row end
    local function info(label: string, basic: boolean?)
        add({id = "info." .. tostring(#rows), kind = "info", label = label, value = "", limit = 0, basic = basic == true, secret = false, lines = false})
    end
    local function text(id: string, label: string, value: string, limit: integer, write: ((value: string) -> string?)?): Row
        return add({id = id, kind = "text", label = label, value = value, limit = limit, basic = false, secret = false, lines = false, write = write})
    end
    local function choice(id: string, label: string, press: (direction: integer) -> string?): Row
        return add({id = id, kind = "choice", label = label, value = "", limit = 0, basic = false, secret = false, lines = false, press = press})
    end
    local function open(id: string, label: string): Row
        return add({id = id, kind = "open", label = label, value = "", limit = 0, basic = false, secret = false, lines = false})
    end
    -- field is the text row of one plain field of the profile.
    local function field(id: string): Row
        local declared = protocol.field(id)
        local row = text(id, declared.title, tostring((draft :: Object)[id] or ""), declared.limit or 512, function(value: string): string? return refusal(editor.set(draft, id, value)) end)
        row.basic = true
        return row
    end

    local diagnostic = form.diagnostic
    local function diagnosis(basic: boolean)
        if not diagnostic then return end
        for _, raw in ipairs(bounds.array(diagnostic.reasons, 64) or {}) do
            local reason = bounds.text(raw, 1024)
            if reason then info(reason, basic) end
        end
        info("Original: " .. (canonical.encode(diagnostic.source) or "Unavailable"), basic)
    end
    -- A stored value no schema reads offers nothing to edit.
    if form.unreadable then diagnosis(true); return rows end

    field("name")
    choice("driver", "Driver: " .. (form.driver_name or draft.driver_binding_ref), function(direction: integer): string?
        if #state.drivers == 0 then return "Choose an installed driver from Profiles" end
        local current = 0
        for index, item in ipairs(state.drivers) do if item.definition_ref == draft.definition_ref then current = index end end
        local chosen = state.drivers[((current - 1 + direction) % #state.drivers) + 1]
        if chosen.definition_ref == draft.definition_ref then return "No other driver is installed" end
        state.driver_choice = chosen
        return nil
    end)
    for line in (forms.permission_summary(form) or ""):gmatch("[^\n]+") do info(line, true) end
    field("role")
    if draft.driver_binding_ref == AGY then
        local account = field("account")
        account.label, account.shown = "Account (optional)", "default (machine login)"
    end
    for _, trait in ipairs(form.traits or {}) do
        local selection = bounds.member(trait.id, draft.active_traits or {}) and "active" or bounds.member(trait.id, draft.requestable or {}) and "requestable" or "off"
        choice("trait." .. trait.id, "Traits: [" .. selection .. "] " .. trait.title .. (trait.gated and " · asks you" or ""),
            function(_direction: integer): string? return refusal(editor.cycle_trait(draft, trait.id)) end)
    end
    for index, grant in ipairs(draft.bee.workspaces or {}) do
        local row = choice("workspace." .. tostring(index), "Sessions on another bee " .. short_id(grant.workspace_id) .. ": " .. session_level(grant.operations) .. " (Space removes)", function(_direction: integer): string?
            local kept = draft.bee.workspaces or {}
            table.remove(kept, index)
            draft.bee.workspaces = #kept > 0 and kept or nil
            return nil
        end)
        row.basic = true
    end
    for index, item in ipairs(state.context) do
        text("context.key." .. tostring(index), "Context key", item.key, 128).edit = function(value: string): string? item.key = value; return nil end
        text("context.value." .. tostring(index), "Context value", item.value, 8192).edit = function(value: string): string? item.value = value; return nil end
    end
    choice("context.add", "Context: Add key/value", function(_direction: integer): string?
        if #state.context >= 24 then return "At most 24 context keys" end
        state.context[#state.context + 1] = {key = "", value = ""}
        return nil
    end)
    choice("answers", "Permission answers: " .. (draft.bee.permission_answers or "provider") .. (form.permission_transport and "" or " · host transport unavailable"), function(_direction: integer): string?
        local current = draft.bee.permission_answers
        if not form.permission_transport then draft.bee.permission_answers = "provider"
        else draft.bee.permission_answers = current == "provider" and "ask" or current == "ask" and "deny" or "provider" end
        return nil
    end)
    if draft._allowed.instructions then
        text("instructions", "System prompt", draft.provider.system_prompt_append or "", editor.MAX_INSTRUCTIONS_BYTES,
            function(value: string): string? return refusal(editor.set_guidance(draft, value)) end).lines = true
    end
    if draft._allowed.workdir then
        local workdir = draft.workdir
        open("workdir", "Folder: " .. (workdir and workdir.root_ref .. (workdir.path ~= "" and "/" .. workdir.path or "") or "Definition folder")).basic = true
    end
    local placement_ref = editor.placement_ref(draft) or editor.NATIVE
    local placement_name = (form.placement_names or {})[placement_ref]
    if #draft._allowed.placements > 1 then
        choice("placement", "Run in: " .. (placement_name or editor.placement_ref(draft) or "Definition default"), function(direction: integer): string?
            local moved, refused = editor.cycle_placement(draft, direction)
            if not moved then return refusal(moved, refused) end
            local refreshed, err = forms.refresh(form)
            if not refreshed then return err or "Placement is unavailable" end
            local typed = state.text.name
            local name = forms.placement_name(refreshed, typed and typed.value or draft.name)
            M.adopt(state, refreshed)
            if name ~= refreshed.draft.name then state.text.name = text_forms.text_new(name, "", protocol.MAX_NAME_BYTES, false) end
            return nil
        end).basic = true
    end

    local errors, unreadable = forms.option_errors(form)
    if unreadable then info(unreadable) end
    local metadata = form.fields or {}
    local options = editor.options(draft)
    table.sort(options, function(a: {name: string}, b: {name: string}): boolean
        local first, second = metadata[a.name] and metadata[a.name].order or 0, metadata[b.name] and metadata[b.name].order or 0
        if first ~= second then return first < second end
        return a.name < b.name
    end)
    for _, group in ipairs(GROUPS) do
        local shown = false
        local function heading() if not shown then info(string.upper(group)); shown = true end end
        if group == "model/provider" then
            local refs = forms.credential_names(form)
            for _, ref in ipairs(refs) do
                if form.credential_keys and form.credential_keys[ref] then
                    heading()
                    local held = form.credential_set and form.credential_set[ref]
                    local provider = #refs > 1 and ref:match("^[^_]+_(.+)_key$") or nil
                    local row = text("key." .. ref, "API key (stored encrypted)" .. (provider and " · " .. provider or ""), "", 65536)
                    row.secret = true
                    row.shown = held == true and "set; type a new key to replace it, Enter keeps, Ctrl+S saves"
                        or held == false and "key not set; type it, Enter keeps, Ctrl+S saves" or "key state unavailable; type it, Enter keeps, Ctrl+S saves"
                end
            end
        end
        for _, option in ipairs(options) do
            local declared = metadata[option.name]
            if declared and (declared.group or "advanced") == group then
                heading()
                if option.kind == "declared" and declared.value_schema then
                    for index, control in ipairs(controls.rows(option.name, declared.value_schema, state.structured[option.name])) do
                        local id = "structured." .. option.name .. "." .. tostring(index)
                        local label = declared.label .. control.label:sub(#option.name + 1)
                        if control.kind == "text" then
                            text(id, label, control.value == nil and "" or tostring(control.value), 4096).edit = function(value: string): string?
                                local err = controls.change(state.structured, control, value)
                                state.errors[id] = err
                                return err
                            end
                        elseif control.kind == "key" then
                            text(id, label, "", 4096).enter = function(value: string): string?
                                rebuilt(state)
                                return controls.change(state.structured, control, value)
                            end
                        else
                            choice(id, label .. (control.kind == "choice" and control.value ~= nil and ": " .. tostring(control.value) or ""), function(direction: integer): string?
                                rebuilt(state)
                                return controls.change(state.structured, control, nil, direction)
                            end)
                        end
                    end
                else
                    local unset = (declared.default == nil and "CLI default" or tostring(declared.default)) .. " (" .. (declared.default_source or "driver schema") .. ")"
                    local note: string? = nil
                    local refused = errors[option.name]
                    if refused then
                        local reason = refused:gsub("^" .. option.name .. ":%s*", "")
                        local position = reason:find(placement_ref, 1, true)
                        if placement_name and position then reason = reason:sub(1, position - 1) .. placement_name .. reason:sub(position + #placement_ref) end
                        note = " · " .. reason
                    end
                    local row: Row
                    if option.kind == "enum" then
                        row = choice("option." .. option.name, declared.label .. ": " .. (option.value == nil and unset or tostring(option.value)) .. (note or ""),
                            function(direction: integer): string? return refusal(editor.cycle_option(draft, option.name, direction)) end)
                    else
                        row = text("option." .. option.name, declared.label, option.value == nil and "" or tostring(option.value), option.max_bytes or 8192,
                            function(value: string): string? return refusal(editor.set_text_option(draft, option.name, value)) end)
                        row.shown, row.note = unset, note
                    end
                    row.basic = bounds.member(option.name, BASIC_OPTIONS) ~= nil
                end
            end
        end
    end
    for _, reason in ipairs(form.unsupported or {}) do info(reason, true) end
    if form.repair_json then
        local row = text("repair", "Profile repair", form.repair_json, 65536)
        row.basic, row.edit = true, function(value: string): string? form.repair_json = value; return nil end
    end

    if not draft.placement or draft.placement.kind == "native" then
        choice("home", "Native home: " .. (draft.placement and draft.placement.home or "Definition default"), function(_direction: integer): string? return refusal(editor.cycle_home(draft)) end)
    end
    diagnosis(false)
    if draft._allowed.thread then
        local thread = draft.thread
        open("thread", "Thread: " .. (thread and (state.thread_titles[thread.thread_id] or thread.thread_id) or "New thread"))
    end
    choice("worktree", "Worktree: " .. (draft.worktree == "dedicated" and "Dedicated git worktree" or "Workspace folder"),
        function(_direction: integer): string? return refusal(editor.set(draft, "worktree", draft.worktree == nil and "dedicated" or nil)) end)
    for _, tool in ipairs(editor.tools(draft)) do
        local waits = ""
        for _, trait in ipairs(tool.needs and form.traits or {}) do if trait.id == tool.needs then waits = " · unavailable until " .. trait.title .. " is on" end end
        choice("tool." .. tool.name, ticked(tool.selected) .. tool.title .. waits, function(_direction: integer): string? return refusal(editor.toggle_tool(draft, tool.name)) end)
        if tool.selected then
            text("mcp." .. tool.name, "MCP scope / traits", tool.scope or "{}", 8192, function(value: string): string? return refusal(editor.set_tool_scope(draft, tool.name, value)) end)
        end
    end
    for _, ref in ipairs(forms.credential_names(form)) do
        local chosen = draft.bee.credential_refs
        choice("credential." .. ref, ticked(chosen == nil or bounds.member(ref, chosen) ~= nil) .. "Credential " .. ref, function(_direction: integer): string?
            draft.bee.credential_refs = toggled(chosen or forms.credential_names(form), ref)
            return nil
        end)
    end
    for _, ref in ipairs(form.leases or {}) do
        choice("lease." .. ref, ticked(bounds.member(ref, draft.bee.approval_leases or {}) ~= nil) .. "Approval lease: " .. ref, function(_direction: integer): string?
            draft.bee.approval_leases = toggled(draft.bee.approval_leases or {}, ref)
            return nil
        end)
    end
    open("refresh", "Refresh runtime options: " .. (form.readiness or "not probed"))
    local placement = draft.placement
    if placement and placement.kind == "docker" then
        local limits = bounds.object((placement.overrides or {}).limits) or {}
        for _, limit in ipairs(DOCKER) do
            local value = limits[limit.name]
            text("docker." .. limit.name, limit.label, value ~= nil and tostring(value) or "", 32, function(typed: string): string? return limit_docker(draft, limit.name, limit.label, typed) end).shown = "Default"
        end
    end
    if state.advanced then return rows end
    local basic: {Row} = {}
    for _, row in ipairs(rows) do if row.basic then basic[#basic + 1] = row end end
    return basic
end

-- typed is the text a person typed into a row, nil for a row nobody edited.
function M.typed(state: State, row: Row): string?
    if row.lines then return state.prompt and state.prompt.value or nil end
    local field = state.text[row.id]
    return field and field.value or nil
end

-- commit takes everything typed into the draft; it returns what refused.
-- options is false when the draft's options are about to be replaced.
function M.commit(state: State, options: boolean): string?
    for _, err in pairs(state.errors) do if options then return err end end
    local advanced = state.advanced
    state.advanced = true
    local rows = M.rows(state)
    state.advanced = advanced
    local draft = state.form.draft
    for _, row in ipairs(rows) do
        local typed = M.typed(state, row)
        if typed and row.write and (options or not row.id:find(".", 1, true)) then
            local err = row.write(typed)
            if err then return err end
        end
    end
    local contextual, context_error = editor.set_context(draft, state.context)
    if not contextual then return context_error end
    for name, allowed in pairs(draft._allowed.options) do
        if options and allowed.kind == "declared" then
            local value = state.structured[name]
            local changed, option_error = editor.set_text_option(draft, name, value ~= nil and canonical.encode(value) or "")
            if not changed then return option_error end
        end
    end
    return nil
end
return M
