-- MIT. Registry-owned Hub inventory snapshot reader.
local registry = require("registry")
local bounds = require("bounds")
local inventory = require("inventory")
local seam = require("seam")
local M = {}

-- captured reads the registry state and its revision; a seam point may
-- replace them.
function M.captured(point: string?): (unknown?, integer?, string?)
    local fixed = bounds.object(point and seam.call(point))
    if fixed then return fixed.state, bounds.count(fixed.revision), nil end
    local snapshot, snapshot_error = registry.snapshot()
    if not snapshot then return nil, nil, tostring(snapshot_error) end
    local state, state_error = snapshot:state()
    if not state then return nil, nil, tostring(state_error) end
    local revision = bounds.count(snapshot:version():id())
    return state, revision, revision == nil and "invalid registry revision" or nil
end

function M.read(): (inventory.Result?, string?)
    local state, revision, problem = M.captured()
    if not state or not revision then return nil, problem end
    return inventory.decode(state, revision)
end

function M.sources(request: unknown): ({[string]: unknown}?, string?)
    local state, revision, problem = M.captured()
    if not state or not revision then return nil, problem end
    return inventory.sources(state, revision, request)
end

return M
