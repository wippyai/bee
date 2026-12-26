-- SPDX-License-Identifier: MIT

local forms = require("forms")
local frame = require("frame")
local appearance = require("appearance")
local profiles = require("profiles")
local M = {}
type State = {fields: {forms.TextField}, selected: integer, status: string, subject: string}
-- What the form asks: the fields a start may set over the profile; a folder
-- is asked as its root and its path.
type Asked = {id: string, title: string, limit: integer}
local asked: {Asked} = {}
for _, id in ipairs({"name", "role", "workdir", "worktree", "account", "resume_ref"}) do
    local field = profiles.field(id)
    if id == "workdir" then
        asked[#asked + 1] = {id = "root_ref", title = "Folder root (optional)", limit = 512}
        asked[#asked + 1] = {id = "path", title = "Folder path (optional)", limit = 512}
    else asked[#asked + 1] = {id = id, title = field.title .. (id == "worktree" and " (optional: dedicated)" or " (optional)"), limit = field.limit or 512} end
end
-- subject names the profile or driver the agent starts from.
function M.new(subject: string): State
    local state: State = {fields = {}, selected = 1, status = "", subject = subject}
    for index, field in ipairs(asked) do state.fields[index] = forms.text_new("", "", field.limit, false) end
    return state
end
function M.value(state: State): (profiles.Overrides?, string?)
    local raw: {[string]: unknown} = {}
    for index, field in ipairs(asked) do
        local value = state.fields[index].value
        if field.id ~= "name" and field.id ~= "role" then value = value:match("^%s*(.-)%s*$") or "" end
        if value ~= "" then raw[field.id] = field.id == "worktree" and value:lower() or value end
    end
    if raw.root_ref or raw.path then raw.workdir = {root_ref = raw.root_ref or "bee.node:machine", path = raw.path or ""} end
    raw.root_ref, raw.path = nil, nil
    return profiles.overrides(raw)
end
function M.input(state: State, event: {[string]: unknown}, drawn: frame.View?): string?
    if event.type == "mouse" and event.action == "press" and event.button == "left" and drawn then
        local hit = frame.hit(drawn.hits, math.floor(tonumber(event.x) or 0), math.floor(tonumber(event.y) or 0))
        if not hit then return nil end
        if hit.kind == "field" and hit.index >= 1 and hit.index <= #asked then state.selected = hit.index; return nil end
        if hit.kind == "cancel" then return "cancel" end
        if hit.kind ~= "open" then return nil end
        event = {type = "key", action = "press", key_type = "enter"}
    end
    if event.type == "key" and event.action ~= "press" then return nil end
    if event.key_type == "escape" or event.key_type == "esc" then return "cancel" end
    if event.key_type == "tab" or event.key_type == "backtab" or event.key_type == "up" or event.key_type == "down" then
        local delta = (event.key_type == "up" or event.key_type == "backtab" or (event.key_type == "tab" and event.shift)) and -1 or 1
        state.selected = math.floor(((state.selected - 1 + delta) % #asked) + 1)
        return nil
    end
    if event.key_type == "enter" then
        local value, err = M.value(state)
        if value then return "open" end
        state.status = err or "Invalid launch options"; return nil
    end
    if forms.text_key(state.fields[state.selected], event) then state.status = "" end
    return nil
end
function M.draw(width: integer, height: integer, preferences: appearance.Preferences, state: State): frame.View
    local painter = frame.new(width, height, preferences)
    frame.header(painter, "START AGENT", state.subject)
    for index, field in ipairs(asked) do
        local row = index + 2
        frame.line(painter, row, (state.selected == index and "› " or "  ") .. field.title .. ": " .. state.fields[index].value, painter.theme.text)
        frame.add_hit(painter, "field", index, "", 1, row, width, 1)
    end
    frame.footer(painter, state.status, frame.hints({{key = "Tab", verb = "field"}}), nil, {
        {kind = "open", key = "Enter", label = "Start agent", enabled = true, primary = true},
        {kind = "cancel", key = "Esc", label = "Cancel", enabled = true},
    })
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter)}
end
return M
