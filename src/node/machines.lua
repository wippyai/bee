-- MIT. Machine names from gossip: each node advertises machine id and name.
local system = require("system")
local seam = require("seam")
local M = {}
M.ID = "bee.machine"
M.NAME = "bee.machine_name"
-- CLIENT marks a node that displays another and is no bee.
M.ROLE = "bee.role"
M.CLIENT = "client"

-- A cluster node with its advertised metadata.
type Member = {id: string, meta: {[string]: string}?}

local function is_bee(member: Member): boolean
    return not (member.meta and member.meta[M.ROLE] == M.CLIENT)
end

-- name or name with the lowest free suffix, case-insensitive.
local function suffixed(name: string, taken: {[string]: boolean}): string
    local found = name
    local count = 2
    while taken[found:lower()] do
        found = name .. "-" .. tostring(count)
        count = count + 1
    end
    return found
end

-- Same-named machines: the lowest id keeps the name, others get -2, -3; clients
-- are omitted.
function M.resolve(members: {Member}): {[string]: string}
    local named: {[string]: string} = {}
    local ids: {string} = {}
    for _, member in ipairs(members) do
        local meta = member.meta
        local machine, name = meta and meta[M.ID], meta and meta[M.NAME]
        if is_bee(member) and machine and name and machine ~= "" and name ~= "" and named[machine] == nil then
            named[machine] = name
            ids[#ids + 1] = machine
        end
    end
    table.sort(ids)
    local taken: {[string]: boolean} = {}
    local shown: {[string]: string} = {}
    for _, machine in ipairs(ids) do
        local name = suffixed(named[machine] or "", taken)
        taken[name:lower()] = true
        shown[machine] = name
    end
    local by_node: {[string]: string} = {}
    for _, member in ipairs(members) do
        local machine = member.meta and member.meta[M.ID]
        if is_bee(member) and machine and shown[machine] then by_node[member.id] = shown[machine] end
    end
    return by_node
end

function M.others(members: {Member}, machine: string): {string}
    local names: {string} = {}
    local seen: {[string]: boolean} = {}
    for _, member in ipairs(members) do
        local id, name = member.meta and member.meta[M.ID], member.meta and member.meta[M.NAME]
        if is_bee(member) and id and name and id ~= machine and not seen[id] then
            seen[id] = true
            names[#names + 1] = name
        end
    end
    return names
end

-- Sorted names of other machines' bees.
function M.peers(members: {Member}, node: string): {string}
    local machine = ""
    for _, member in ipairs(members) do
        if member.id == node and member.meta and member.meta[M.ID] then machine = member.meta[M.ID] end
    end
    local names = M.others(members, machine)
    table.sort(names, function(a: string, b: string): boolean return a:lower() < b:lower() end)
    return names
end

function M.members(): {Member}
    local found: {Member} = {}
    local reported = (seam.call("bee.node.machines.members") :: {Member}?) or system.cluster.members() or {}
    for _, member in ipairs(reported) do
        if type(member.id) == "string" then found[#found + 1] = {id = member.id, meta = member.meta} end
    end
    return found
end

function M.bees(members: {Member}): {string}
    local found: {string} = {}
    for _, member in ipairs(members) do
        if is_bee(member) then found[#found + 1] = member.id end
    end
    return found
end

function M.nodes(): {string}
    return M.bees(M.members())
end

function M.read(): {[string]: string}
    return M.resolve(M.members())
end

return M
