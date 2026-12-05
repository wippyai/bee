local configuration = require("configuration")
local configure_protocol = require("configure_protocol")
local universal = require("universal")

local function handle(request: configure_protocol.Request): {[string]: unknown}
    if request.provider_ref ~= nil or request.provider ~= nil then
        return {ok = false, error = "agy accepts no provider configuration"}
    end
    local files = {}
    if request.gateway ~= nil then
        if #request.gateway.hooks > 0 then
            local hook_file, hook_error = configuration.hooks_file(request.gateway)
            if not hook_file then return {ok = false, error = tostring(hook_error)} end
            files[#files + 1] = hook_file
        end
        if #request.gateway.tools > 0 then
            local mcp_file, mcp_error = configuration.mcp_file(request.gateway)
            if not mcp_file then return {ok = false, error = tostring(mcp_error)} end
            files[#files + 1] = mcp_file
        end
    end
    -- Agy has no alternate config-home variable. The private HOME holds the
    -- user-level files it always loads, so no extra customization root is added.
    return {ok = true, delivery = {arguments = {}, files = files}}
end

return {handle = universal.configure("agy", {agy = handle})}
