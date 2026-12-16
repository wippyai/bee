-- MIT. Only agent.trait entries state which tools a trait carries and what a
-- trait is called. A launch policy or the outside-client profile names a host
-- surface; a tool list it states only narrows what that surface offers, as a
-- host surface's own tool list narrows its active traits. The object form of
-- gateway_surface stays the documented host extension point; Bee's own entries use none.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local surface = require("surface")
type Object = {[string]: unknown}
local SURFACE_HOLDERS = {["bee.launch_policy"] = true, ["bee.gateway.external_profile"] = true}
local function shipped(): {Object}
    local found = assert(registry.find({[".kind"] = "registry.entry"}))
    local entries: {Object} = {}
    for _, raw in ipairs(found) do
        local entry = assert(bounds.object(raw))
        local id = assert(bounds.id(entry.id))
        if not id:match("^bee%.tests[.:]") then entries[#entries + 1] = entry end
    end
    return entries
end
local function inline_traits(value: unknown): boolean
    for _, raw in ipairs(bounds.array(value, 256) or {}) do
        local trait = bounds.object(raw)
        if trait and (trait.tools ~= nil or trait.title ~= nil) then return true end
    end
    return false
end
local function define_tests()
    test.describe("Trait registry", function()
        test.it("states trait tools and titles only in agent.trait entries", function()
            local offenders: {string} = {}
            for _, entry in ipairs(shipped()) do
                local meta = bounds.object(entry.meta) or {}
                local data = bounds.object(entry.data) or {}
                if meta.type ~= "agent.trait" then
                    local declared = bounds.object(data.gateway_surface)
                    if inline_traits(data.traits) or (declared and inline_traits(declared.traits)) then
                        offenders[#offenders + 1] = tostring(entry.id)
                    end
                end
            end
            test.eq(table.concat(offenders, ","), "")
        end)
        test.it("lets a launch policy or profile state a tool list only as a narrowing of its host surface", function()
            local pinned = assert(registry.snapshot())
            local offenders: {string} = {}
            for _, entry in ipairs(shipped()) do
                local meta = bounds.object(entry.meta) or {}
                local data = bounds.object(entry.data) or {}
                local id = tostring(entry.id)
                if SURFACE_HOLDERS[meta.type] then
                    if type(data.gateway_surface) ~= "string" then
                        if data.gateway_tools ~= nil or data.gateway_surface ~= nil then offenders[#offenders + 1] = id end
                    elseif not surface.expand(pinned, data, false) then
                        offenders[#offenders + 1] = id
                    end
                elseif meta.type ~= "agent.trait" and meta.type ~= "bee.gateway.host_surface"
                    and (data.gateway_tools ~= nil or data.mcp_tools ~= nil) then
                    offenders[#offenders + 1] = id
                end
                if meta.type == "bee.gateway.host_surface" and not surface.host(pinned, id) then offenders[#offenders + 1] = id end
            end
            test.eq(table.concat(offenders, ","), "")
        end)
    end)
end
return test.run_cases(define_tests)
