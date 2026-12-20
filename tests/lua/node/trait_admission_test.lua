-- MIT. What every stock launch policy admits to an agent, with and without a
-- saved profile and with an installed application trait: the offered tools,
-- the base tools, the active, freely selectable and requestable traits, the
-- tools each trait carries, and the tools a granted trait shows. Computed
-- through the launch policy decoder and the gateway surface admission.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local policy = require("launch_policy")
local surface = require("surface")
local catalog = require("catalog")
local mcp = require("mcp")
local folds = require("tool_folds")
local profiles = require("profile_protocol")
local app_identity = require("app_identity")
local app_install = require("app_install")
local external_profile = require("external_profile")

type Object = {[string]: unknown}
local WORKSPACE = string.rep("e", 32)
local APP = "bee.tests.node:tools_app"
local DRIVERS = {"agy", "claude", "codex", "grok", "muse", "opencode", "pi"}
local WINDOW_TOOLS = {"app_tools", "application_open", "capabilities", "components", "delivery", "docs", "hub_install", "overlay", "profile", "publish",
    "question", "session_await", "session_cancel", "session_catalog", "session_get", "session_join", "session_list", "session_manage", "session_open",
    "session_run", "session_send", "tests", "thread_message", "thread_read"}
local BATCH_TOOLS = {"profile", "question", "session_await", "session_cancel", "session_catalog", "session_get", "session_join", "session_list",
    "session_manage", "session_open", "session_run", "session_send", "thread_message", "thread_read"}
local CONSENT = {"bee.app:runtime", "bee.app:share", "bee.app:tools", "bee.hub:library"}

local function fixture_path(_ref: string): (string?, string?) return "/usr/bin/fixture", nil end

local function sorted(list: {string}): string
    local copy: {string} = {}
    for _, item in ipairs(list) do copy[#copy + 1] = item end
    table.sort(copy)
    return #copy == 0 and "-" or table.concat(copy, ",")
end

-- visible names the tools a selection shows, leaving out those already shown
-- without it.
local function visible(configured: surface.Surface, allowed: {string}, active: {string}, shown: {string}?): string
    local tools, err = catalog.select(configured.catalog, configured.ceiling, configured.base_tools, allowed, active)
    if not tools then return "refused: " .. tostring(err) end
    local names: {string} = {}
    for _, tool in ipairs(tools) do
        if not (shown and bounds.member(tool.name, shown)) then names[#names + 1] = tool.name end
    end
    return sorted(names)
end

local function selection(tools: {string}, scopes: {[string]: Object}?): {unknown}
    local items: {unknown} = {}
    for _, name in ipairs(tools) do items[#items + 1] = {tool = name, scope = scopes and scopes[name] or {}} end
    return items
end

-- A saved profile as the launch receives it: decoded by the profile protocol
-- and rendered into launch preferences.
local function saved(driver: string, mode: string, mcp_items: {unknown}, active: {string}, requestable: {string}): profiles.LaunchPreferences
    local profile, invalid = profiles.profile({schema_revision = "bee.agent-profile@3", name = "Golden",
        definition_ref = "bee.driver." .. driver .. ".profiles:default_" .. mode, driver_binding_ref = "bee.drivers." .. driver .. ".binding:binding",
        provider = {}, bee = {mcp = mcp_items}, active_traits = active, requestable = requestable})
    if not profile then error(tostring(invalid)) end
    return assert(profiles.preferences(profile))
end

-- render states what the gateway admits for a surface over the offered tools.
-- A launch reaches it through the policy decoder's offered tools and surface,
-- as the carrier hands both to gateway admission.
local function render(raw: Object, tools: {string}, workspace: string?, app_trait: string?): string
    local configured, initial, surface_error = surface.prepare(raw, mcp.TOOLS, tools, workspace)
    if not configured or not initial then return "admission refused: " .. tostring(surface_error) end
    local requestable = configured.access and configured.access.traits or {}
    local lines: {string} = {"offered " .. sorted(tools), "base " .. sorted(configured.base_tools), "active " .. sorted(initial.active),
        "free " .. sorted(configured.allowed_traits), "requestable " .. sorted(requestable),
        "visible " .. visible(configured, configured.allowed_traits, initial.active)}
    local shown: {string} = {}
    for _, tool in ipairs(catalog.select(configured.catalog, configured.ceiling, configured.base_tools, configured.allowed_traits, initial.active) or {}) do shown[#shown + 1] = tool.name end
    local traits: {string} = {}
    for _, trait in ipairs(configured.catalog.traits) do traits[#traits + 1] = trait.id end
    table.sort(traits)
    for _, id in ipairs(traits) do
        for _, trait in ipairs(configured.catalog.traits) do
            if trait.id == id then lines[#lines + 1] = "trait " .. id .. " " .. sorted(trait.tools) end
        end
    end
    for _, id in ipairs(traits) do
        if bounds.member(id, requestable) then
            local granted, grant_error = surface.grant(configured, {id})
            lines[#lines + 1] = "grant " .. id .. " " .. (granted and visible(granted, granted.allowed_traits, {id}, shown) or "refused: " .. tostring(grant_error))
        end
    end
    local text = table.concat(lines, "\n")
    if app_trait then text = (text:gsub(app_trait:gsub("%p", "%%%0"), "APP")) end
    return text
end

local function admitted(ref: string, selected: profiles.LaunchPreferences?, workspace: string?, app_trait: string?): string
    local decoded, decode_error = policy.decode(ref, assert(registry.get(ref)), fixture_path, selected)
    if not decoded then return "policy refused: " .. tostring(decode_error) end
    local tools = decoded.gateway_tools
    local raw: Object = {}
    for key, item in pairs(decoded.gateway_surface or {tools = {}, traits = {}, base_tools = tools, active_traits = {}, fixed_context = {}, dynamic_keys = {}}) do raw[key] = item end
    if selected then raw.profile = selected.bee end
    return render(raw, tools, workspace, app_trait)
end

local GOLDEN: {[string]: string} = {
    batch = [==[
offered profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read
base profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read
active -
free -
requestable -
visible profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read]==],
    batch_profile = [==[
offered profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read
base profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read
active -
free -
requestable -
visible profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read]==],
    batch_profile_empty = [==[
offered -
base -
active -
free -
requestable -
visible -]==],
    batch_profile_trait = [==[
policy refused: bee.driver.claude.security:launch_policy_claude_batch: trait outside launch ceiling: bee.app:share]==],
    external = [==[
pairing bee.mcp:read
offered app_tools,application_open,capabilities,components,delivery,docs,elevation,http_request,hub_install,hub_publish,overlay,process_run,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read,workspace
base -
active -
free -
requestable bee.app:runtime,bee.app:share,bee.app:tools,bee.hub:library,bee.mcp:authoring,bee.mcp:capabilities,bee.mcp:notes,bee.mcp:packages,bee.mcp:profiles,bee.mcp:read,bee.mcp:sessions,bee.node:workspace
visible -
trait bee.app:runtime application_open
trait bee.app:share publish
trait bee.app:tools app_tools
trait bee.hub:library components,hub_install
trait bee.mcp:authoring delivery,overlay,tests
trait bee.mcp:capabilities elevation,http_request,process_run
trait bee.mcp:notes question,thread_message
trait bee.mcp:packages hub_publish
trait bee.mcp:profiles profile
trait bee.mcp:read capabilities,docs,thread_read
trait bee.mcp:sessions session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send
trait bee.node:workspace workspace
grant bee.app:runtime application_open
grant bee.app:share publish
grant bee.app:tools app_tools
grant bee.hub:library components,hub_install
grant bee.mcp:authoring delivery,overlay,tests
grant bee.mcp:capabilities elevation,http_request,process_run
grant bee.mcp:notes question,thread_message
grant bee.mcp:packages hub_publish
grant bee.mcp:profiles profile
grant bee.mcp:read capabilities,docs,thread_read
grant bee.mcp:sessions session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send
grant bee.node:workspace workspace]==],
    window = [==[
offered app_tools,application_open,capabilities,components,delivery,docs,hub_install,overlay,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read,workspace
base capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
active -
free -
requestable bee.app:runtime,bee.app:share,bee.app:tools,bee.hub:library,bee.node:workspace
visible capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
trait bee.app:runtime application_open
trait bee.app:share publish
trait bee.app:tools app_tools
trait bee.hub:library components,hub_install
trait bee.node:workspace workspace
grant bee.app:runtime application_open
grant bee.app:share publish
grant bee.app:tools app_tools
grant bee.hub:library components,hub_install
grant bee.node:workspace workspace]==],
    window_app = [==[
offered app_tools,application_open,capabilities,components,delivery,docs,hub_install,overlay,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read,workspace
base capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
active -
free -
requestable bee.app:runtime,bee.app:share,APP,bee.hub:library,bee.node:workspace
visible capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
trait bee.app:runtime application_open
trait bee.app:share publish
trait APP notes_add,notes_list
trait bee.hub:library components,hub_install
trait bee.node:workspace workspace
grant bee.app:runtime application_open
grant bee.app:share publish
grant APP notes_add,notes_list
grant bee.hub:library components,hub_install
grant bee.node:workspace workspace]==],
    window_app_active = [==[
offered app_tools
base -
active -
free -
requestable APP
visible -
trait APP notes_add,notes_list
grant APP notes_add,notes_list]==],
    window_app_requestable = [==[
offered app_tools,application_open,capabilities,components,delivery,docs,hub_install,overlay,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
base capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
active -
free -
requestable APP
visible capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
trait bee.app:runtime application_open
trait bee.app:share publish
trait APP notes_add,notes_list
trait bee.hub:library components,hub_install
grant APP notes_add,notes_list]==],
    window_profile_active = [==[
offered app_tools,application_open,capabilities,components,delivery,docs,hub_install,overlay,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
base capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
active -
free -
requestable bee.app:runtime,bee.app:share,bee.app:tools,bee.hub:library
visible capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
trait bee.app:runtime application_open
trait bee.app:share publish
trait bee.app:tools app_tools
trait bee.hub:library components,hub_install
grant bee.app:runtime application_open
grant bee.app:share publish
grant bee.app:tools app_tools
grant bee.hub:library components,hub_install]==],
    window_profile_empty = [==[
offered -
base -
active -
free -
requestable -
visible -]==],
    window_profile_folded = [==[
offered hub_install,profile,session_manage,thread_read
base profile,session_manage,thread_read
active -
free -
requestable bee.hub:library
visible profile,session_manage,thread_read
trait bee.hub:library hub_install
grant bee.hub:library hub_install]==],
    window_profile_narrowed = [==[
offered docs,publish,session_list,thread_read
base docs,session_list,thread_read
active -
free -
requestable bee.app:share
visible docs,session_list,thread_read
trait bee.app:share publish
grant bee.app:share publish]==],
    window_profile_plain = [==[
offered app_tools,application_open,capabilities,components,delivery,docs,hub_install,overlay,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
base capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
active -
free -
requestable -
visible capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
trait bee.app:runtime application_open
trait bee.app:share publish
trait bee.app:tools app_tools
trait bee.hub:library components,hub_install]==],
    window_profile_requestable = [==[
offered app_tools,application_open,capabilities,components,delivery,docs,hub_install,overlay,profile,publish,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
base capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
active -
free -
requestable bee.app:runtime,bee.app:share,bee.app:tools,bee.hub:library
visible capabilities,delivery,docs,overlay,profile,question,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
trait bee.app:runtime application_open
trait bee.app:share publish
trait bee.app:tools app_tools
trait bee.hub:library components,hub_install
grant bee.app:runtime application_open
grant bee.app:share publish
grant bee.app:tools app_tools
grant bee.hub:library components,hub_install]==],
    window_profile_unbacked = [==[
policy refused: bee.driver.claude.security:launch_policy_claude_window: gateway_surface: trait outside launch ceiling: bee.app:share]==],
}

local function check(name: string, actual: string)
    test.eq(actual, GOLDEN[name], name)
end

local function define_tests()
    test.describe("Trait admission of stock launch policies", function()
        test.it("admits the same surface under every window policy without a saved profile", function()
            for _, driver in ipairs(DRIVERS) do
                check("window", admitted("bee.driver." .. driver .. ".security:launch_policy_" .. driver .. "_window", nil))
            end
        end)
        test.it("admits the same surface under every batch policy without a saved profile", function()
            for _, driver in ipairs(DRIVERS) do
                check("batch", admitted("bee.driver." .. driver .. ".security:launch_policy_" .. driver .. "_batch", nil))
            end
            check("batch", admitted("bee.driver.codex.security:launch_policy_codex_named_batch", nil))
        end)
        test.it("admits a window profile choosing every tool with every consent trait requestable", function()
            for _, driver in ipairs(DRIVERS) do
                check("window_profile_requestable", admitted("bee.driver." .. driver .. ".security:launch_policy_" .. driver .. "_window",
                    saved(driver, "window", selection(WINDOW_TOOLS), {}, CONSENT)))
            end
        end)
        test.it("admits a window profile holding every consent trait active", function()
            check("window_profile_active", admitted("bee.driver.claude.security:launch_policy_claude_window",
                saved("claude", "window", selection(WINDOW_TOOLS), {"bee.app:runtime", "bee.app:share", "bee.hub:library"}, {"bee.app:tools"})))
        end)
        test.it("admits a window profile with no traits", function()
            check("window_profile_plain", admitted("bee.driver.claude.security:launch_policy_claude_window",
                saved("claude", "window", selection(WINDOW_TOOLS), {}, {})))
        end)
        test.it("admits a narrowed window profile", function()
            check("window_profile_narrowed", admitted("bee.driver.claude.security:launch_policy_claude_window",
                saved("claude", "window", selection({"docs", "session_list", "thread_read", "publish"}, {thread_read = {scope = "own"}}), {}, {"bee.app:share"})))
        end)
        test.it("admits a window profile choosing no MCP tool", function()
            check("window_profile_empty", admitted("bee.driver.claude.security:launch_policy_claude_window",
                saved("claude", "window", {}, {}, {})))
        end)
        test.it("admits a window profile whose folded tool names moved to their carriers", function()
            local moved = folds.selection({{tool = "profile_get", scope = {}}, {tool = "session_close", scope = {}}, {tool = "install_request", scope = {}}, {tool = "thread_read", scope = {}}})
            check("window_profile_folded", admitted("bee.driver.claude.security:launch_policy_claude_window",
                saved("claude", "window", moved, {}, {"bee.hub:library"})))
        end)
        test.it("refuses to launch the alpha.32 shape holding a consent trait without its tool", function()
            check("window_profile_unbacked", admitted("bee.driver.claude.security:launch_policy_claude_window",
                saved("claude", "window", selection({"thread_read", "docs"}), {"bee.app:share"}, {"bee.hub:library"})))
        end)
        test.it("admits a batch profile and refuses a trait outside the batch ceiling", function()
            check("batch_profile", admitted("bee.driver.claude.security:launch_policy_claude_batch",
                saved("claude", "batch", selection(BATCH_TOOLS), {}, {})))
            check("batch_profile_empty", admitted("bee.driver.claude.security:launch_policy_claude_batch",
                saved("claude", "batch", {}, {}, {})))
            check("batch_profile_trait", admitted("bee.driver.claude.security:launch_policy_claude_batch",
                saved("claude", "batch", selection(BATCH_TOOLS), {}, {"bee.app:share"})))
        end)
        test.it("admits an installed application trait under the window policy", function()
            local installed = app_install.install(WORKSPACE, APP, {"bee.tests.node:tools_add", "bee.tests.node:tools_list"})
            local trait = assert(app_identity.trait(WORKSPACE, APP, nil))
            local ref = "bee.driver.claude.security:launch_policy_claude_window"
            local plain = admitted(ref, nil, WORKSPACE, trait)
            local requestable = admitted(ref, saved("claude", "window", selection(WINDOW_TOOLS), {}, {trait, "bee.app:tools"}), WORKSPACE, trait)
            local active = admitted(ref, saved("claude", "window", {}, {trait}, {}), WORKSPACE, trait)
            app_install.remove(installed.ids)
            check("window_app", plain)
            check("window_app_requestable", requestable)
            check("window_app_active", active)
        end)
    end)
    test.describe("Trait admission of the outside-client profile", function()
        test.it("admits nothing before approval and each requestable trait's tools once granted", function()
            local configured = assert(external_profile.current())
            local raw: Object = {}
            for key, item in pairs(configured.surface) do raw[key] = item end
            check("external", "pairing " .. sorted(configured.traits) .. "\n" .. render(raw, configured.tools, nil, nil))
        end)
    end)
end
return test.run_cases(define_tests)
