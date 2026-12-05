-- MIT. Typed Antigravity CLI (agy) configuration delivery under an empty callee scope.
-- Agy accepts no host provider configuration. Gateway tools and command hooks
-- are rendered as safe-relative user-level configuration files of the private
-- HOME the profile declares. Command hooks use the host-selected Bee
-- executable and return admitted permission gate decisions.
local configure_protocol_types = require("configure_protocol_types")
local hash = require("hash")
local canonical = require("canonical")
local quote = require("quote")
local configure_protocol = require("configure_protocol")
local hook_limits = require("hook_limits")

local M = {}

M.REVISION = "bee.agy-config@1"
M.MCP_REVISION = "bee.agy-mcp@3"
M.HOOKS_REVISION = "bee.agy-hooks@3"
M.USER_DIRECTORY = ".gemini/config"

function M.render_mcp(gateway: configure_protocol_types.GatewayInput): string
    local url = "http://" .. gateway.endpoint .. "/mcp/" .. gateway.action_id
    local doc = {
        mcpServers = {
            bee = {
                serverUrl = url,
                headers = {
                    Authorization = "",
                },
            },
        },
    }
    local encoded, err = canonical.encode(doc)
    if not encoded then error("render mcp: " .. tostring(err)) end
    return encoded .. "\n"
end

function M.mcp_file(gateway: configure_protocol_types.GatewayInput): (configure_protocol_types.Configuration?, string?)
    local content = M.render_mcp(gateway)
    local digest, hash_error = hash.sha256(content)
    if hash_error or not digest then return nil, "mcp digest failed" end
    return {
        revision = M.MCP_REVISION,
        secret_fields = {{path = {"mcpServers", "bee", "headers", "Authorization"}, environment = gateway.token_environment, prefix = "Bearer "}},
        path = M.USER_DIRECTORY .. "/mcp_config.json",
        content = content,
        digest = digest,
        provider_ref = configure_protocol.GATEWAY_PROVIDER_REF,
    }, nil
end

-- Agy uses matcher groups for tool events and flat entries for Stop.
function M.hooks_file(gateway: configure_protocol_types.GatewayInput): (configure_protocol_types.Configuration?, string?)
    local executable = gateway.hook_command
    if not executable then return nil, "agy hooks require the host-selected hook command" end
    local hook_token = gateway.hook_token_environment
    if not hook_token then return nil, "agy hooks require a separate hook credential environment" end
    local selected: {[string]: unknown} = {}
    for _, event in ipairs(gateway.hooks) do
        if event ~= "SessionStart" and event ~= "UserPromptSubmit" and event ~= "PreToolUse" and event ~= "PostToolUse" and event ~= "Stop" and event ~= "PermissionRequest" then
            return nil, "agy does not support gateway hook event " .. event
        end
        local native_event = event == "UserPromptSubmit" and "PreInvocation" or (event == "PermissionRequest" and "PreToolUse" or event)
        local command_event = (event == "UserPromptSubmit" or event == "Stop" or event == "PermissionRequest" or event == "PreToolUse") and ("agy:" .. event) or event
        local command = quote.line({executable, "hook-post", gateway.endpoint, gateway.action_id, hook_token, command_event})
        local handler = {type = "command", command = command, timeout = event == "PermissionRequest" and hook_limits.PERMISSION_SECONDS or hook_limits.COMMAND_SECONDS}
        if event == "Stop" or event == "UserPromptSubmit" or event == "SessionStart" then
            selected[native_event] = {handler}
        else
            local groups = selected[native_event]
            if type(groups) ~= "table" then groups = {} end
            table.insert(groups, {matcher = "", hooks = {handler}})
            selected[native_event] = groups
        end
    end
    local content, content_error = canonical.encode({bee = selected})
    if not content then return nil, content_error end
    content = content .. "\n"
    local digest, digest_error = hash.sha256(content)
    if not digest then return nil, "hook configuration digest failed" end
    return {revision = M.HOOKS_REVISION, path = M.USER_DIRECTORY .. "/hooks.json", content = content,
        digest = digest, provider_ref = configure_protocol.GATEWAY_PROVIDER_REF}, nil
end
return M
