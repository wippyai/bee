-- MIT. What content arriving from outside Bee may declare for the platform to
-- read. A meta.type of the platform vocabulary is one Bee code discovers and
-- must be one the host's ceiling lists; any other type is the content's own.
-- Bee alone runs a terminal command with its own security, assigns an
-- application role or a contract's default binding, and an entry speaks for
-- an application only of its own package.
local M = {}

type Facts = {meta_type: string?, command: boolean, application_ref: string?, role: boolean, binding_default: boolean}
type Problem = {code: string, message: string}

local PLATFORM_PREFIXES = {"bee.", "agent.", "harness.", "docker."}
local PLATFORM_TYPES: {[string]: boolean} = {tool = true, test = true, migration = true, bootloader = true}

function M.platform_type(value: string): boolean
    if PLATFORM_TYPES[value] then return true end
    for _, prefix in ipairs(PLATFORM_PREFIXES) do
        if value:sub(1, #prefix) == prefix then return true end
    end
    return false
end

local function text(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > 160 or value:find("%c") then return nil end
    return value
end

function M.facts(entry: {[string]: unknown}): Facts
    local meta = type(entry.meta) == "table" and entry.meta or {}
    local data = type(entry.data) == "table" and entry.data or {}
    local application = type(meta.application) == "table" and meta.application or {}
    local binding_default = false
    if entry.kind == "contract.binding" and type(data.contracts) == "table" then
        for _, bound in ipairs(data.contracts) do
            if type(bound) == "table" and bound.default == true then binding_default = true end
        end
    end
    return {meta_type = text(meta.type), command = meta.command ~= nil, application_ref = text(meta.application_ref),
        role = application.role ~= nil, binding_default = binding_default}
end

-- problems lists what an entry may not declare: types are the platform types
-- the host admits and owns answers whether an id is the package's own entry.
function M.problems(facts: Facts, types: {[string]: boolean}?, owns: (string) -> boolean): {Problem}
    local found: {Problem} = {}
    local declared = facts.meta_type
    if declared and M.platform_type(declared) and not (types and types[declared]) then
        found[#found + 1] = {code = "TYPE_DENIED", message = "declares " .. declared .. ", which this host does not admit for this content"}
    end
    if facts.command then
        found[#found + 1] = {code = "COMMAND_DENIED", message = "declares meta.command, a terminal command only Bee declares"}
    end
    if facts.role then
        found[#found + 1] = {code = "ROLE_DENIED", message = "declares meta.application.role, which only Bee assigns"}
    end
    if facts.binding_default then
        found[#found + 1] = {code = "BINDING_DENIED", message = "binding makes itself a contract's default binding"}
    end
    local application = facts.application_ref
    if application and not owns(application) then
        found[#found + 1] = {code = "APPLICATION_DENIED", message = "names application " .. application .. ", which its package does not ship"}
    end
    return found
end

return M
