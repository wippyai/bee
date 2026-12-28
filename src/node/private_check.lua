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

-- answers gives one answer per path, in order. A relative path lies below the
-- node's working folder, as a project-based directory entry does.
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

-- ready is why the node cannot locate its private state, asked at its start.
function M.ready(): string?
    local _, err = M.answers({}, "inside")
    return err
end

-- inside is why a folder is refused as a place to work: it is, or lies in,
-- Bee's private state.
function M.inside(path: string): string?
    return refusal(path, "inside")
end

-- reaches is why a folder is refused where its whole tree is exposed: it is,
-- lies in or holds Bee's private state.
function M.reaches(path: string): string?
    return refusal(path, "tree")
end

-- masked is the mounts that hide Bee's folders in the mounted ones: the empty
-- folder, read-only, over each. A source that is refused refuses them all.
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

-- masks is the mask mounts for the folders a container is given. They are
-- the last mounts of the container, so none exposes a folder they cover.
function M.masks(mounts: {Mount}, empty: string): ({Mount}?, string?)
    local sources: {string} = {}
    for _, mount in ipairs(mounts) do sources[#sources + 1] = mount.source end
    local answers, err = M.answers(sources, "mask")
    if not answers then return nil, err end
    return M.masked(mounts, answers, empty)
end

return M
