-- MIT. Hive membership seen by a display from cluster events and a later read;
-- each join or departure outdates earlier serving checks.
local bounds = require("bounds")

-- generation: latest check; serving: found an owner.
type Member = {generation: integer, serving: boolean}
type Membership = {members: {[string]: Member}, generation: integer}
-- An answer counts while it is the node's latest.
type Check = {node: string, generation: integer}
type Change = {node: string, serving: boolean}

local M = {}

function M.new(): Membership
    return {members = {}, generation = 0}
end

function M.member(state: Membership, node: string): Check
    state.generation = state.generation + 1
    local current = state.members[node]
    if current then current.generation = state.generation
    else state.members[node] = {generation = state.generation, serving = false} end
    return {node = node, generation = state.generation}
end

-- A join returns a check; a departure of a server returns the change.
function M.observe(state: Membership, event: unknown): (Check?, Change?)
    if type(event) ~= "table" then return nil, nil end
    local node = bounds.id(event.path)
    if not node then return nil, nil end
    if event.kind == "node.joined" then return M.member(state, node), nil end
    if event.kind ~= "node.left" then return nil, nil end
    local current = state.members[node]
    if not current then return nil, nil end
    state.members[node] = nil
    if current.serving then return nil, {node = node, serving = false} end
    return nil, nil
end

function M.served(state: Membership, check: Check, serving: boolean): Change?
    local current = state.members[check.node]
    if not current or current.generation ~= check.generation or current.serving == serving then return nil end
    current.serving = serving
    return {node = check.node, serving = serving}
end

function M.nodes(state: Membership): {string}
    local found: {string} = {}
    for node, member in pairs(state.members) do
        if member.serving then found[#found + 1] = node end
    end
    table.sort(found)
    return found
end

return M
