-- MIT.
local registry = require("registry")
local resolver = require("resolver")
local M = {}
type Placement = {binding_id: string, binding_digest: string, methods: {[string]: string}}
function M.resolve(): Placement
    local selected, err = resolver.resolve(registry.snapshot(), nil)
    if not selected then error("resolve fixture placement: " .. tostring(err)) end
    return selected
end
return M
