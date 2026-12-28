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
        for _, event in ipairs(request.gateway.hooks) do
            if event == "Status" then
                local status_file, status_error = configuration.status_file(request.gateway)
                if not status_file then return {ok = false, error = tostring(status_error)} end
                files[#files + 1] = status_file
            end
        end
        if #request.gateway.tools > 0 then
            local mcp_file, mcp_error = configuration.mcp_file(request.gateway)
            if not mcp_file then return {ok = false, error = tostring(mcp_error)} end
            files[#files + 1] = mcp_file
        end
    end
    -- Agy reads its configuration from HOME; the private HOME holds the
    -- user-level files agy always loads.
    return {ok = true, delivery = {arguments = {}, files = files}}
end

return {handle = universal.configure("agy", {agy = handle})}
