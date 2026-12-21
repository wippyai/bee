-- SPDX-License-Identifier: MIT

local forms = require("forms")
local frame = require("frame")
local appearance = require("appearance")
local profiles = require("profiles")
local M = {}
type State = {fields: {forms.TextField}, selected: integer, status: string, subject: string}
local labels = {"Name (optional)", "Role (optional)", "Folder root (optional)", "Folder path (optional)", "Worktree (optional: dedicated)", "Account (optional)", "Resume ID (optional)"}
-- subject names the profile or driver the agent starts from.
function M.new(subject: string): State
    return {fields = {forms.text_new("", "", 80, false), forms.text_new("", "", 256, false),
        forms.text_new("", "", 512, false), forms.text_new("", "", 512, false),
        forms.text_new("", "", 16, false), forms.text_new("", "", 32, false), forms.text_new("", "", 128, false)}, selected = 1, status = "", subject = subject}
end
function M.value(state: State): (profiles.Overrides?, string?)
    local raw: {[string]: unknown} = {}
    local values: {string} = {}
    for _, field in ipairs(state.fields) do values[#values + 1] = field.value end
    if values[1] ~= "" then raw.name = values[1] end
    if values[2] ~= "" then raw.role = values[2] end
    if values[3] ~= "" or values[4] ~= "" then
        raw.workdir = {root_ref = values[3] ~= "" and values[3] or "bee.node:machine", path = values[4]}
    end
    local worktree = (values[5]:match("^%s*(.-)%s*$") or ""):lower()
    if worktree ~= "" then raw.worktree = worktree end
    local account = values[6]:match("^%s*(.-)%s*$") or ""
    if account ~= "" then raw.account = account end
    local resume = values[7]:match("^%s*(.-)%s*$") or ""
    if resume ~= "" then raw.resume_ref = resume end
    return profiles.overrides(raw)
end
function M.input(state: State, event: {[string]: unknown}, drawn: frame.View?): string?
    if event.type == "mouse" and event.action == "press" and event.button == "left" and drawn then
        local hit = frame.hit(drawn.hits, math.floor(tonumber(event.x) or 0), math.floor(tonumber(event.y) or 0))
        if not hit then return nil end
        if hit.kind == "field" and hit.index >= 1 and hit.index <= #labels then state.selected = hit.index; return nil end
        if hit.kind == "cancel" then return "cancel" end
        if hit.kind ~= "open" then return nil end
        event = {type = "key", action = "press", key_type = "enter"}
    end
    if event.type == "key" and event.action ~= "press" then return nil end
    if event.key_type == "escape" or event.key_type == "esc" then return "cancel" end
    if event.key_type == "tab" or event.key_type == "backtab" or event.key_type == "up" or event.key_type == "down" then
        local delta = (event.key_type == "up" or event.key_type == "backtab" or (event.key_type == "tab" and event.shift)) and -1 or 1
        state.selected = math.floor(((state.selected - 1 + delta) % #labels) + 1)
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
    for index, label in ipairs(labels) do
        local row = index + 2
        frame.line(painter, row, (state.selected == index and "› " or "  ") .. label .. ": " .. state.fields[index].value, painter.theme.text)
        frame.add_hit(painter, "field", index, "", 1, row, width, 1)
    end
    frame.footer(painter, state.status, frame.hints({{key = "Tab", verb = "field"}}), nil, {
        {kind = "open", key = "Enter", label = "Start agent", enabled = true, primary = true},
        {kind = "cancel", key = "Esc", label = "Cancel", enabled = true},
    })
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter)}
end
return M
