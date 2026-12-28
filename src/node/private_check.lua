-- SPDX-License-Identifier: MIT
-- Asks the node where paths stand to its private folders.
local funcs = require("funcs")
local bounds = require("bounds")
local M = {}
M.FUNCTION = "bee.node:private_state"

type Relation = {inside: string?, contains: {string}}
M.Relation = Relation
type Mount = {source: string, target: string, read_only: boolean?}
M.Mount = Mount

-- relations answers one relation per path, in order. A relative path lies
-- below the node's working folder, as a project-based directory entry does.
function M.relations(paths: {string}, mask: boolean?): ({Relation}?, string?)
    if #paths == 0 then return {}, nil end
    local raw, call_error = funcs.call(M.FUNCTION, {paths = paths, mask = mask == true})
    if call_error then return nil, "private state check failed: " .. tostring(call_error) end
    local reply = bounds.object(raw)
    local rows = reply and reply.ok == true and bounds.array(reply.relations, 128) or nil
    if not reply or not rows or #rows ~= #paths then
        return nil, "private state check failed: " .. tostring(reply and reply.error or "no answer")
    end
    local found: {Relation} = {}
    for index, item in ipairs(rows) do
        local row = bounds.object(item)
        local below = row and bounds.array(row.contains or {}, 16) or nil
        if not row or not below then return nil, "private state check failed: malformed answer" end
        local contains: {string} = {}
        for _, value in ipairs(below) do contains[#contains + 1] = tostring(value) end
        local inside: string? = nil
        if row.inside ~= nil then inside = tostring(row.inside) end
        found[index] = {inside = inside, contains = contains}
    end
    return found, nil
end

-- masked is the bind mounts a container gets for folders that stand so to the
-- private state: a source that is private is refused, and each private folder
-- below a source lies under the empty folder, read-only.
function M.masked(mounts: {Mount}, relations: {Relation}, empty: string): ({Mount}?, string?)
    local planned: {Mount} = {}
    local masks: {Mount} = {}
    for index, mount in ipairs(mounts) do
        local relation = relations[index]
        if not relation then return nil, "private state check is incomplete" end
        if relation.inside then return nil, "the folder is Bee's private state: " .. mount.source end
        planned[#planned + 1] = mount
        for _, below in ipairs(relation.contains) do
            masks[#masks + 1] = {source = empty, target = (mount.target:gsub("/+$", "")) .. "/" .. below, read_only = true}
        end
    end
    for _, mask in ipairs(masks) do planned[#planned + 1] = mask end
    return planned, nil
end

-- mounts is the mount plan for the folders a container is given.
function M.mounts(mounts: {Mount}, empty: string): ({Mount}?, string?)
    local sources: {string} = {}
    for _, mount in ipairs(mounts) do sources[#sources + 1] = mount.source end
    local relations, err = M.relations(sources, true)
    if not relations then return nil, err end
    return M.masked(mounts, relations, empty)
end

-- inside is why a folder is refused as a place to work: it is, or lies in,
-- Bee's private state.
function M.inside(path: string): string?
    local found, err = M.relations({path})
    if not found then return err end
    if found[1].inside then return "the folder is Bee's private state: " .. path end
    return nil
end

-- reaches is why a folder is refused where its whole tree is exposed: it is,
-- lies in or holds Bee's private state.
function M.reaches(path: string): string?
    local found, err = M.relations({path})
    if not found then return err end
    if found[1].inside or #found[1].contains > 0 then return "the folder reaches Bee's private state: " .. path end
    return nil
end

return M
