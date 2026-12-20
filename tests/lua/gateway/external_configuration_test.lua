-- SPDX-License-Identifier: MIT
local test = require("test")
local configuration = require("configuration")
local json = require("json")
local bounds = require("bounds")
local STATE = "/srv/work folder/.bee"
local function define_tests()
    test.describe("External MCP configuration", function()
        test.it("renders stdio configuration for Claude Code and Codex with one token disclosure", function()
            local rendered = assert(configuration.render("Terminal Claude", STATE, "client-1", "fixture-token"))
            local _, occurrences = rendered:gsub("fixture%-token", "")
            test.eq(occurrences, 1)
            test.is_true(rendered:find("export BEE_MCP_TOKEN='fixture-token'", 1, true) ~= nil)
            test.is_true(rendered:find("claude mcp add bee -e BEE_MCP_TOKEN=\"$BEE_MCP_TOKEN\" -- bee --state '" .. STATE .. "' mcp serve --action client-1", 1, true) ~= nil)
            test.is_true(rendered:find('env_vars = ["BEE_MCP_TOKEN"]', 1, true) ~= nil)
            test.is_true(rendered:find("http://", 1, true) == nil)
            test.is_true(rendered:find("bearer_token_env_var", 1, true) == nil)
            local raw = assert(rendered:match("```json\n(.-)\n```"))
            local document = assert(bounds.object(json.decode(raw)))
            local bee = assert(bounds.object(assert(bounds.object(document.mcpServers)).bee))
            test.eq(bee.type, "stdio")
            test.eq(bee.command, "bee")
            local expected = {"--state", STATE, "mcp", "serve", "--action", "client-1"}
            local args = assert(bounds.object({list = bee.args})).list
            test.is_true(type(args) == "table")
            for index, value in ipairs(expected) do test.eq((args :: {string})[index], value) end
            test.eq(assert(bounds.object(bee.env)).BEE_MCP_TOKEN, "${BEE_MCP_TOKEN}")
            local toml = assert(rendered:match("```toml\n(.-)\n```"))
            test.is_true(toml:find("[mcp_servers.bee]", 1, true) ~= nil)
            test.is_true(toml:find('command = "bee"', 1, true) ~= nil)
            test.is_true(toml:find('args = ["--state", "' .. STATE .. '", "mcp", "serve", "--action", "client-1"]', 1, true) ~= nil)
        end)
        test.it("refuses relative or unquotable state paths and malformed identifiers", function()
            for _, state in ipairs({"relative/.bee", ".bee", "/folder/it's/.bee", "/folder/\n/.bee", ""}) do
                test.is_nil(configuration.render("client", state, "client-1", "fixture-token"))
            end
            test.is_nil(configuration.render("client", STATE, "../client", "fixture-token"))
            test.is_nil(configuration.render("client", STATE, "client-1", "bad'\nvalue"))
        end)
        test.it("resolves exact registered workspaces without falling back to home", function()
            local catalog = {
                home = "home-id",
                workspaces = {
                    {id = "home-id", path = "/srv/home", label = "home"},
                    {id = "proj-id", path = "/srv/project", label = "project"},
                },
            }
            local home, home_err = configuration.resolve_workspace(catalog, nil)
            test.is_nil(home_err)
            test.eq(assert(home).id, "home-id")
            test.eq(assert(home).path, "/srv/home")
            local project, project_err = configuration.resolve_workspace(catalog, "proj-id")
            test.is_nil(project_err)
            test.eq(assert(project).id, "proj-id")
            test.eq(assert(project).path, "/srv/project")
            for _, bad in ipairs({"unknown-id", "", " proj-id", "proj-id/", "bad\nid"}) do
                local resolved, err = configuration.resolve_workspace(catalog, bad)
                test.is_nil(resolved)
                test.is_true(type(err) == "string")
            end
            local missing_home, missing_home_err = configuration.resolve_workspace({home = "absent", workspaces = catalog.workspaces}, nil)
            test.is_nil(missing_home)
            test.is_true(type(missing_home_err) == "string")
            local no_home, no_home_err = configuration.resolve_workspace({workspaces = catalog.workspaces}, nil)
            test.is_nil(no_home)
            test.is_true(type(no_home_err) == "string")
        end)
    end)
end
return test.run_cases(define_tests)
