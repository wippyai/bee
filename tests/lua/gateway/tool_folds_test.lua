-- MIT. Folded gateway tools: the name of a tool another tool carries is
-- retired.
local test = require("test")
local mcp = require("mcp")
local surface = require("surface")
local function define_tests()
    test.describe("Folded gateway tools", function()
        test.it("retires every folded name so no component redeclares it", function()
            for _, name in ipairs({"session_close", "session_remove", "session_rename", "profile_get", "profile_list", "profile_put",
                "request_capability", "capability_status", "install_request", "uninstall_request", "install_status",
                "publish_request", "publish_status"}) do
                test.is_true(mcp.is_retired_tool(name), name)
                test.is_nil(mcp.tool(name), name)
                local raw = {tools = {{name = name, operation = "bee.test:legacy", description = "legacy",
                    policies = {"bee.gateway.env:tool_session_policy_ref"}, schema = {type = "object", additionalProperties = false},
                    annotations = {readOnlyHint = false}}}, traits = {}, base_tools = {}, active_traits = {}, fixed_context = {}, dynamic_keys = {}}
                test.is_nil((surface.prepare(raw, mcp.TOOLS, {name})))
            end
            for _, name in ipairs({"session_manage", "profile", "elevation", "hub_install", "hub_publish"}) do
                test.is_false(mcp.is_retired_tool(name))
                test.not_nil(mcp.tool(name), name)
            end
        end)
    end)
end
return test.run_cases(define_tests)
