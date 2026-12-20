-- SPDX-License-Identifier: MIT
local json = require("json")
local bounds = require("bounds")
local M = {}
type Workspace = {id: string, path: string, label: string}
function M.resolve_workspace(catalog: unknown, requested: string?): (Workspace?, string?)
    local state = bounds.object(catalog)
    if not state then return nil, "The running node returned no workspace catalog" end
    local id: string?
    if requested ~= nil then
        id = bounds.id(requested)
    else
        id = bounds.id(state.home)
    end
    if not id then return nil, requested ~= nil and "Workspace id is invalid" or "The running node has no home workspace" end
    local entries = bounds.array(state.workspaces, 1024)
    if not entries then return nil, "The running node returned no workspace list" end
    for _, raw in ipairs(entries) do
        local item = bounds.object(raw)
        if item and type(item.id) == "string" and type(item.path) == "string" and type(item.label) == "string" and item.id == id then
            return {id = item.id, path = item.path, label = item.label}, nil
        end
    end
    return nil, requested ~= nil and ("Workspace " .. id .. " is not registered on the running node") or "The running node's home workspace is not registered"
end
local function absolute(state: string): boolean
    return #state > 1 and #state <= 4096 and (state:sub(1, 1) == "/" or state:match("^%a:[\\/]") ~= nil)
        and not state:find("[%c']")
end
function M.render(name: string, state: string, action: string, token: string): (string?, string?)
    if not absolute(state) then return nil, "invalid node state directory" end
    if not bounds.id(action) or action:find("[^%w_:%-%.]") then return nil, "invalid gateway action" end
    if #token == 0 or #token > 128 or token:find("[^%w+/=_%-%.]") then return nil, "invalid gateway token" end
    local arguments = {"--state", state, "mcp", "serve", "--action", action}
    local encoded, err = json.encode({mcpServers = {bee = {type = "stdio", command = "bee", args = arguments, env = {BEE_MCP_TOKEN = "${BEE_MCP_TOKEN}"}}}})
    if not encoded then return nil, tostring(err) end
    local quoted: {string} = {}
    for index, value in ipairs(arguments) do
        local item, item_error = json.encode(value)
        if not item then return nil, tostring(item_error) end
        quoted[index] = item
    end
    return name .. " is connected. Save the token now; Bee shows it once.\n"
        .. "export BEE_MCP_TOKEN='" .. token .. "'\n\n.mcp.json:\n```json\n" .. encoded .. "\n```\n\n"
        .. "claude mcp add bee -e BEE_MCP_TOKEN=\"$BEE_MCP_TOKEN\" -- bee --state '" .. state .. "' mcp serve --action " .. action .. "\n\n"
        .. 'Codex config.toml:\n```toml\n[mcp_servers.bee]\ncommand = "bee"\nargs = [' .. table.concat(quoted, ", ") .. ']\nenv_vars = ["BEE_MCP_TOKEN"]\n```', nil
end
return M
