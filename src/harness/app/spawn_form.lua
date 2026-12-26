-- SPDX-License-Identifier: MIT

local tty = require("tty")
local bounds = require("bounds")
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
function M.input(state: State, event: tty.TTYEvent, drawn: frame.View?): string?
    local pressed, hit = frame.pressed(event), drawn and frame.clicked(event, drawn.hits)
    if hit and hit.kind == "field" then state.selected = hit.index end
    if pressed == "esc" or hit and hit.kind == "cancel" then return "cancel" end
    if pressed == "enter" or hit and hit.kind == "open" then
        local value, err = M.value(state)
        state.status = err or ""
        return value and "open" or nil
    end
    if bounds.member(pressed, {"tab", "backtab", "up", "down"}) then
        local back = pressed == "up" or pressed == "backtab" or pressed == "tab" and event.shift == true
        state.selected = math.floor((state.selected - 1 + (back and -1 or 1)) % #asked + 1)
    elseif forms.text_key(state.fields[state.selected], event) then state.status = "" end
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
    return frame.view(painter)
end
return M
