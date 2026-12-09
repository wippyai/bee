-- MIT. The names of the machines of the hive as the gossip reports them: each
-- node advertises the id of its machine and the name its person gave it, so a
-- rename reaches every node through the cluster membership.
local system = require("system")
local seam = require("seam")
local M = {}
M.ID = "bee.machine"
M.NAME = "bee.machine_name"
-- ROLE is advertised as CLIENT by a node that displays another node and is
-- not a bee.
M.ROLE = "bee.role"
M.CLIENT = "client"

-- A member is a cluster node with the metadata it advertises.
type Member = {id: string, meta: {[string]: string}?}

-- is_bee reports whether member is a bee, not a display client.
local function is_bee(member: Member): boolean
    return not (member.meta and member.meta[M.ROLE] == M.CLIENT)
end

-- suffixed is name, or name with the lowest suffix from -2 up that taken does
-- not hold; names compare without regard to case.
local function suffixed(name: string, taken: {[string]: boolean}): string
    local found = name
    local count = 2
    while taken[found:lower()] do
        found = name .. "-" .. tostring(count)
        count = count + 1
    end
    return found
end

-- resolve names the machine of each node. Two machines advertising one name
-- are told apart the same way on every node: the machine with the lowest id
-- keeps the name and the others take -2, -3 in id order. Nodes that advertise
-- no machine and display clients are left out.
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

-- others lists the names the nodes of machines other than machine advertise.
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

-- peers lists, sorted, the names of the other machines' bees as seen from node.
function M.peers(members: {Member}, node: string): {string}
    local machine = ""
    for _, member in ipairs(members) do
        if member.id == node and member.meta and member.meta[M.ID] then machine = member.meta[M.ID] end
    end
    local names = M.others(members, machine)
    table.sort(names, function(a: string, b: string): boolean return a:lower() < b:lower() end)
    return names
end

-- members reads the cluster's nodes with their advertised metadata.
function M.members(): {Member}
    local found: {Member} = {}
    local reported = (seam.call("bee.node.machines.members") :: {Member}?) or system.cluster.members() or {}
    for _, member in ipairs(reported) do
        if type(member.id) == "string" then found[#found + 1] = {id = member.id, meta = member.meta} end
    end
    return found
end

-- bees lists the ids of the members that are bees, without the display clients.
function M.bees(members: {Member}): {string}
    local found: {string} = {}
    for _, member in ipairs(members) do
        if is_bee(member) then found[#found + 1] = member.id end
    end
    return found
end

-- nodes lists the ids of the cluster's bees.
function M.nodes(): {string}
    return M.bees(M.members())
end

-- read names the machine of each node of the cluster.
function M.read(): {[string]: string}
    return M.resolve(M.members())
end

return M
