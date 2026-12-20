-- MIT. Configurable MCP descriptions. Host admission supplies authority;
-- neither a tool declaration nor trait activation grants permissions.
local bounds = require("bounds")
local json = require("json")
local agent_tool = require("agent_tool")
local agent_trait = require("agent_trait")
local session_tools = require("session_tools")
local M = {}
type Object = {[string]: unknown}
type Tool = session_tools.Tool
type Trait = agent_trait.Declaration
type Catalog = {tools: {Tool}, traits: {Trait}}
local function reference(value: unknown): string?
    local id = bounds.id(value)
    if not id or not id:match("^[%w_.%-]+:[%w_.%-]+$") then return nil end
    return id
end
local function list(value: unknown, limit: integer): ({unknown}?, string?)
    if type(value) ~= "table" then return nil, "expected list" end
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then return nil, "invalid list key" end
        count = count + 1
    end
    if count > limit then return nil, "list exceeds bound" end
    local result: {unknown} = {}
    for index = 1, count do
        if value[index] == nil then return nil, "sparse list" end
        result[index] = value[index]
    end
    return result, nil
end
local function decode_traits(raw_traits: unknown, names: {[string]: boolean}): ({Trait}?, string?)
    local traits, traits_error = list(raw_traits, 64)
    if not traits then return nil, traits_error end
    local result: {Trait} = {}
    local ids: {[string]: boolean} = {}
    for _, raw_trait in ipairs(traits) do
        local trait, trait_error = agent_trait.declaration(raw_trait)
        if not trait then return nil, trait_error end
        if ids[trait.id] then return nil, "duplicate trait " .. trait.id end
        for _, name in ipairs(trait.tools) do if not names[name] then return nil, "trait references unknown tool" end end
        ids[trait.id] = true
        result[#result + 1] = trait
    end
    return result, nil
end
-- decode_tools validates a tool list without round-tripping empty lists through JSON.
function M.decode_tools(raw_tools: unknown): ({Tool}?, string?)
    if type(raw_tools) == "table" and next(raw_tools) == nil then return {}, nil end
    local decoded, err = M.decode({tools = raw_tools, traits = {}})
    if not decoded then return nil, err end
    return decoded.tools, nil
end
M.validate_traits = decode_traits
function M.decode(raw: unknown): (Catalog?, string?)
    local encoded, encode_error = json.encode(raw)
    if not encoded or encode_error or #encoded > 131072 then return nil, "catalog exceeds JSON bound" end
    local copied, copy_error = json.decode(encoded)
    if copy_error then return nil, "invalid catalog JSON" end
    local value = bounds.object(copied)
    if not value then return nil, "catalog must be an object" end
    local extra = bounds.fields(value, {"tools", "traits"})
    if extra then return nil, extra end
    local tools, tools_error = list(value.tools, 128)
    if not tools then return nil, tools_error end
    local result: Catalog = {tools = {}, traits = {}}
    local names: {[string]: boolean} = {}
    for _, raw_tool in ipairs(tools) do
        local tool = bounds.object(raw_tool)
        if not tool then return nil, "tool must be an object" end
        local invalid = bounds.fields(tool, {"name", "title", "operation", "description", "policies", "schema", "annotations", "application", "consent"})
        if invalid then return nil, invalid end
        local name, operation = bounds.line(tool.name, 64), reference(tool.operation)
        local description = bounds.text(tool.description, 4096)
        local policies = bounds.ids(tool.policies, true)
        local schema, annotations = bounds.object(tool.schema), bounds.object(tool.annotations)
        if not name or name == "session" or name == "call_tool" or not name:match("^[%w_.%-]+$") or names[name] or not operation or not description
            or not policies or #policies == 0 or #policies > 8 or not schema or not annotations
            or (tool.application ~= nil and tool.application ~= true) then
            return nil, "invalid or duplicate tool declaration"
        end
        for _, policy in ipairs(policies) do if not reference(policy) then return nil, "invalid policy reference" end end
        if not agent_tool.valid_schema(schema) then
            return nil, "tool schema must be an object schema in the supported subset"
        end
        if not agent_tool.valid_annotations(annotations) then
            return nil, "tool annotations must be booleans from the MCP annotation set"
        end
        names[name] = true
        result.tools[#result.tools + 1] = {name = name, title = bounds.line(tool.title, 80), operation = operation, description = description,
            policies = policies, schema = schema, annotations = annotations, application = tool.application == true or nil, consent = tool.consent == true or nil}
    end
    local decoded_traits, traits_error = decode_traits(value.traits, names)
    if not decoded_traits then return nil, traits_error end
    result.traits = decoded_traits
    return result, nil
end
-- The base tool set and selectable traits are host-admitted. Activating a
-- trait can never widen the independent tool ceiling, even if its declaration
-- was changed after the host selected it.
function M.select(catalog: Catalog, ceiling: {string}, base: {string}, allowed_traits: {string}, active: {string}): ({Tool}?, string?)
    local permitted: {[string]: boolean} = {}
    local selected: {[string]: boolean} = {}
    local known: {[string]: Tool} = {}
    local traits: {[string]: Trait} = {}
    local selectable: {[string]: boolean} = {}
    for _, tool in ipairs(catalog.tools) do known[tool.name] = tool end
    for _, trait in ipairs(catalog.traits) do traits[trait.id] = trait end
    for _, name in ipairs(ceiling) do
        if not known[name] then return nil, "admitted tool is unavailable" end
        permitted[name] = true
    end
    for _, id in ipairs(allowed_traits) do selectable[id] = true end
    for _, name in ipairs(base) do
        if not permitted[name] then return nil, "base tool exceeds admission" end
        selected[name] = true
    end
    for _, id in ipairs(active) do
        local trait = traits[id]
        if not selectable[id] or not trait then return nil, "trait is not admitted or unavailable" end
        for _, name in ipairs(trait.tools) do
            if not permitted[name] then return nil, "trait tool exceeds admission" end
            selected[name] = true
        end
    end
    local tools: {Tool} = {}
    for _, tool in ipairs(catalog.tools) do if selected[tool.name] then tools[#tools + 1] = tool end end
    return tools, nil
end
type FrameworkTool = {alias: string, operation: string, description: string, schema: Object, annotations: Object}
-- from_framework: project an admitted agent closure's selected function
-- tools and traits into catalog declarations. The MCP name is an adapter
-- alias for the function id, never a second tool definition: authority
-- stays with the host policies the caller supplies per function id, and the
-- function still executes under a host-selected scope.
function M.from_framework(framework: unknown, policies: unknown): (Catalog?, string?)
    local value = bounds.object(framework)
    if not value then return nil, "framework closure must be an object" end
    local extra = bounds.fields(value, {"tools", "traits"})
    if extra then return nil, extra end
    local declared_tools, tools_error = list(value.tools, 32)
    local declared_traits, traits_error = list(value.traits, 64)
    if not declared_tools then return nil, tools_error end
    if not declared_traits then return nil, traits_error end
    local host = bounds.object(policies)
    if not host then return nil, "host policies must be an object" end
    local result: Catalog = {tools = {}, traits = {}}
    local names: {[string]: boolean} = {}
    for _, raw_tool in ipairs(declared_tools) do
        local tool = bounds.object(raw_tool)
        if not tool then return nil, "tool must be an object" end
        local invalid = bounds.fields(tool, {"alias", "operation", "description", "schema", "annotations"})
        if invalid then return nil, invalid end
        local name, operation = bounds.line(tool.alias, 64), reference(tool.operation)
        local description = bounds.text(tool.description, 4096)
        local schema, annotations = bounds.object(tool.schema), bounds.object(tool.annotations)
        if not name or name == "session" or name == "call_tool" or not name:match("^[%w_.%-]+$") or names[name] then
            return nil, "invalid or duplicate framework tool"
        end
        if not operation or not description or not schema or not annotations then
            return nil, "invalid or duplicate framework tool"
        end
        local tool_name: string = name or ""
        local operation_id: string = operation or ""
        if not agent_tool.valid_schema(schema) then
            return nil, "tool schema must be an object schema in the supported subset"
        end
        if not agent_tool.valid_annotations(annotations) then
            return nil, "tool annotations must be booleans from the MCP annotation set"
        end
        local admitted = bounds.ids(host[operation_id], true)
        if not admitted or #admitted == 0 or #admitted > 8 then return nil, "no host policy admits tool " .. operation_id end
        for _, policy in ipairs(admitted) do if not reference(policy) then return nil, "invalid policy reference" end end
        names[tool_name] = true
        result.tools[#result.tools + 1] = {name = tool_name, operation = operation_id, description = description,
            policies = admitted, schema = schema, annotations = annotations}
    end
    local ids: {[string]: boolean} = {}
    for _, raw_trait in ipairs(declared_traits) do
        local trait, trait_error = agent_trait.declaration(raw_trait)
        if not trait then return nil, trait_error end
        if ids[trait.id] then return nil, "duplicate trait " .. trait.id end
        for _, name in ipairs(trait.tools) do if not names[name] then return nil, "trait references unknown tool" end end
        ids[trait.id] = true
        result.traits[#result.traits + 1] = trait
    end
    return result, nil
end
return M
