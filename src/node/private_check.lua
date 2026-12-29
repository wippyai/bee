-- SPDX-License-Identifier: MIT
-- Asks the node whether folders may be used beside its private state.
local funcs = require("funcs")
local bounds = require("bounds")
local M = {}
M.FUNCTION = "bee.node:private_state"

type Mode = "inside" | "tree" | "mask"
type Answer = {allowed: boolean, reason: string?, masks: {string}?}
M.Answer = Answer
type Mount = {source: string, target: string, read_only: boolean?}
M.Mount = Mount

-- One answer per path; relative paths lie under the node's working folder.
function M.answers(paths: {string}, mode: Mode): ({Answer}?, string?)
    local raw, call_error = funcs.call(M.FUNCTION, {paths = paths, mode = mode})
    if call_error then return nil, "private state check failed: " .. tostring(call_error) end
    local reply = bounds.object(raw)
    local rows = reply and reply.ok == true and bounds.array(reply.answers, 128) or nil
    if not reply or not rows or #rows ~= #paths then
        return nil, "private state check failed: " .. tostring(reply and reply.error or "no answer")
    end
    local found: {Answer} = {}
    for index, item in ipairs(rows) do
        local row = bounds.object(item)
        local listed = row and bounds.array(row.masks or {}, 16) or nil
        if not row or not listed or type(row.allowed) ~= "boolean" then return nil, "private state check failed: malformed answer" end
        local masks: {string} = {}
        for _, value in ipairs(listed) do masks[#masks + 1] = tostring(value) end
        local reason: string? = nil
        if row.reason ~= nil then reason = tostring(row.reason) end
        found[index] = {allowed = row.allowed == true, reason = reason, masks = masks}
    end
    return found, nil
end

local function refusal(path: string, mode: Mode): string?
    local found, err = M.answers({path}, mode)
    if not found then return err end
    if not found[1].allowed then return found[1].reason or "refused" end
    return nil
end

-- Why the node cannot locate its private state.
function M.ready(): string?
    local _, err = M.answers({}, "inside")
    return err
end

-- Why a folder in Bee's private state is refused as a workplace.
function M.inside(path: string): string?
    return refusal(path, "inside")
end

-- Why a folder holding private state is refused for tree exposure.
function M.reaches(path: string): string?
    return refusal(path, "tree")
end

-- Read-only empty mounts over Bee's folders; a refused source refuses all.
function M.masked(mounts: {Mount}, answers: {Answer}, empty: string): ({Mount}?, string?)
    local found: {Mount} = {}
    for index, mount in ipairs(mounts) do
        local answer = answers[index]
        if not answer then return nil, "private state check is incomplete" end
        if not answer.allowed then return nil, (answer.reason or "refused") .. ": " .. mount.source end
        for _, name in ipairs(answer.masks or {}) do
            found[#found + 1] = {source = empty, target = (mount.target:gsub("/+$", "")) .. "/" .. name, read_only = true}
        end
    end
    return found, nil
end

-- Masks mount last so nothing exposes covered folders.
function M.masks(mounts: {Mount}, empty: string): ({Mount}?, string?)
    local sources: {string} = {}
    for _, mount in ipairs(mounts) do sources[#sources + 1] = mount.source end
    local answers, err = M.answers(sources, "mask")
    if not answers then return nil, err end
    return M.masked(mounts, answers, empty)
end

return M
