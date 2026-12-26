-- MIT. What one start may do, as a set of plain statements a person can read.
-- A later start of the same session that may do more than the last approved
-- one needs the person again; doing less, or the same under changed
-- measurements, does not. Every choice a start is frozen from counts, unless
-- it is named here as giving no power. Pure.
local bounds = require("bounds")
local canonical = require("canonical")
local profiles = require("profiles")
local harness_types = require("harness_types")
local M = {}
-- Can holds each power, with its size where more of it is more power; cannot
-- holds what the start is kept from.
type Authority = {can: {[string]: integer | boolean}, cannot: {[string]: boolean}}
type Basis = {driver: string, choice: harness_types.Choice, profile: profiles.Profile, credentials: {string}, conversation: string?}
type Object = {[string]: unknown}
-- Names, measurements, wording and durations. A gateway surface arranges the
-- tools the policy names; the traits it offers are asked for one by one.
local SILENT: {[string]: boolean} = {}
for _, name in ipairs({"ref", "digest", "name", "schema_revision", "definition_ref", "driver_binding_ref", "role", "context", "thread", "agent_ref", "spec_digest", "owner_component_revision",
    "model", "effort", "system_prompt_append", "instructions", "instruction_builder", "option_provenance", "agent_model_map", "fixture", "allowed_overrides", "placement_profiles",
    "acceptance_ref", "fixture_digest", "stop_grace_ms", "drain_ms", "runner_drain_ms", "retain_ms", "gateway_surface", "host_environment",
    "required_cleanup", "required_exit_observation", "placement"}) do SILENT[name] = true end
local SAY: {[string]: string} = {executables = "run", environment = "set the variable", env = "set the variable", gateway_tools = "use the Bee tool", gateway_hooks = "report the event",
    active_traits = "use the trait", requestable = "ask for the trait", permission_mode = "run in the permission mode", permission_answers = "answer permission questions by",
    files = "the folder", workspaces = "work with other workspaces", options = "run with the option", prepare_options = "run with the option", tool_allow = "use the tool",
    provider_ref = "use the provider", account = "use the account", worktree = "work in a worktree", workdir = "work in the folder", mounts = "the mounted folder",
    network = "run in a container on the network", image_ref = "run the image", image_recipe_ref = "run the image built by", user = "run as the user", approval_leases = "use the standing approval",
    agent_delegates = "start the agent", mcp = "use the Bee tool"}
local function text(value: unknown): string
    if type(value) == "string" then return value end
    return tostring(canonical.encode(value))
end
local function state(held: Authority, say: string, value: unknown)
    if type(value) == "number" then held.can[say] = math.floor(value)
    elseif value == true then held.can[say] = true
    elseif value ~= nil and value ~= false then held.can[say .. " " .. text(value)] = true end
end
local function add(held: Authority, name: string, value: unknown, parent: string?)
    if value == nil or SILENT[name] then return end
    if name == "tool_deny" then
        for _, tool in ipairs(bounds.array(value) or {}) do held.cannot["use the tool " .. text(tool)] = true end
        return
    end
    local say = SAY[name] or (parent and parent .. " " .. name) or name:gsub("_", " ")
    if type(value) ~= "table" then state(held, say, value); return end
    local list = bounds.array(value)
    if list then
        for _, item in ipairs(list) do
            local object = bounds.object(item)
            if object and object.access ~= nil then
                local place: Object = {}
                for key, field in pairs(object) do if key ~= "access" then place[key] = field end end
                held.can["read " .. say .. " " .. text(place)] = true
                if object.access == "write" then held.can["write " .. say .. " " .. text(place)] = true end
            else state(held, say, item) end
        end
    elseif name == "workdir" then state(held, say, value)
    else for key, field in pairs(value) do add(held, tostring(key), field, say) end end
end
-- of names every power of a start and its value.
function M.of(basis: Basis): Authority
    local held: Authority = {can = {}, cannot = {}}
    local choice, profile = basis.choice, basis.profile
    for name, value in pairs(choice.policy) do add(held, name, value) end
    for name, value in pairs(profile) do if name ~= "provider" and name ~= "bee" then add(held, name, value) end end
    for name, value in pairs(profile.provider) do add(held, name, value) end
    for name, value in pairs(profile.bee) do add(held, name, value) end
    state(held, "use the driver", basis.driver)
    state(held, "continue the conversation", basis.conversation)
    for _, name in ipairs(basis.credentials) do state(held, "sign in with", name) end
    for _, name in ipairs(choice.hooks) do state(held, "report the event", name) end
    local placed = choice.placement_profile
    if choice.placement_binding.placement_kind == "docker" and placed then
        for name, value in pairs(placed.profile) do if name ~= "placement_binding" and name ~= "interactive_route_ref" then add(held, name, value) end end
        return held
    end
    held.can["run directly on this machine"] = true
    local place = profile.placement
    if not place or place.kind ~= "native" or place.home == "machine" then held.can["use your own home folder"] = true end
    if profile.worktree ~= "dedicated" then held.can["work in the folder itself"] = true end
    return held
end
-- wider lists what the wanted start may do beyond the approved one.
function M.wider(approved: unknown, wanted: Authority): {string}
    local last = bounds.object(approved) or {}
    local can, cannot = bounds.object(last.can) or {}, bounds.object(last.cannot) or {}
    local more: {string} = {}
    for power, value in pairs(wanted.can) do
        local held = can[power]
        if type(value) == "number" then
            if type(held) ~= "number" or value > held then more[#more + 1] = power .. " " .. tostring(value) end
        elseif held ~= true then more[#more + 1] = power end
    end
    for power in pairs(cannot) do if not wanted.cannot[power] then more[#more + 1] = power end end
    table.sort(more)
    return more
end
return M
