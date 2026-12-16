-- MIT. The action that guards a Hive operation: the route entry serving the
-- operation's prefix names an action for each operation it accepts, and the
-- application operations the supervisor serves itself are guarded by
-- bee.application.<operation>. An operation no single route declares has no
-- action and is refused.
local registry = require("registry")
local bounds = require("bounds")
local protocol = require("protocol")

type Result = {action: string?, error: string?}

local APPLICATION: {[string]: string} = {["application.call"] = "bee.application.call",
    ["application.discover"] = "bee.application.discover", ["application.tests"] = "bee.application.tests"}

local function action(raw: unknown): Result
    local request = bounds.object(raw)
    local op = request and bounds.line(request.op, 96)
    if not op then return {action = nil, error = "operation is malformed"} end
    if APPLICATION[op] then return {action = APPLICATION[op], error = nil} end
    local prefix, name = op:match("^([^.]+)%.(.+)$")
    if not prefix or not name then return {action = nil, error = "unknown operation " .. op} end
    local entries, find_error = registry.find({["meta.type"] = protocol.ROUTE})
    if not entries then return {action = nil, error = "routes unavailable: " .. tostring(find_error)} end
    local actions: {[string]: unknown}? = nil
    local serving = 0
    for _, entry in ipairs(entries) do
        local data = bounds.object(entry.data)
        if data and data.prefix == prefix then
            serving = serving + 1
            actions = bounds.object(data.actions)
        end
    end
    if serving > 1 then return {action = nil, error = "ambiguous route " .. prefix} end
    local guarded = actions and bounds.line(actions[name], 128)
    if not guarded then return {action = nil, error = "unknown operation " .. op} end
    return {action = guarded, error = nil}
end

return {action = action}
