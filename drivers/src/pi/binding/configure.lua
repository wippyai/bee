-- SPDX-License-Identifier: MIT
-- Pi reads its model providers from <agent dir>/models.json and its MCP
-- servers from <agent dir>/mcp.json. The endpoint provider template projects
-- either the Anthropic base URL override or one OpenAI-compatible custom
-- provider into models.json; the gateway projects Bee's MCP server into
-- mcp.json. Keys and tokens stay in the environment and are referenced by name.
local configure_protocol = require("configure_protocol")
local shared = require("shared")
local universal = require("universal")
local bounds = require("bounds")
local canonical = require("canonical")
local hash = require("hash")

local PROVIDER = "endpoint"
local MODELS_PATH = ".pi/agent/models.json"
local MCP_PATH = ".pi/agent/mcp.json"
local ANTHROPIC = "anthropic-messages"
local OPENAI = "openai-completions"

type Object = {[string]: unknown}

local function file(revision: string, path: string, document: Object, provider_ref: string): (configure_protocol.Configuration?, string?)
    local content, encode_error = canonical.encode(document)
    if not content then return nil, tostring(encode_error) end
    local digest = hash.sha256(content)
    if not digest then return nil, "pi configuration digest unavailable" end
    return {revision = revision, path = path, content = content, digest = digest, provider_ref = provider_ref}, nil
end

local function key_environment(value: unknown): string?
    local name = bounds.id(value)
    if name and name:match("^[A-Z][A-Z0-9_]*$") then return name end
    return nil
end

-- models renders the selected endpoint provider and the arguments that
-- select it.
local function models(request: configure_protocol.Request): ({string}?, configure_protocol.Configuration?, string?)
    local options = request.option_values or {}
    local entry = bounds.object(request.provider)
    local meta = entry and bounds.object(entry.meta)
    local data = entry and bounds.object(entry.data)
    if not request.provider_ref or not meta or meta.type ~= "bee.pi_provider" or not data then
        return nil, nil, "pi configuration needs the selected endpoint provider"
    end
    local api = data.api
    local allowed = api == OPENAI and {"api", "base_url", "plain_http", "model", "key_environment"} or {"api", "base_url", "plain_http"}
    if (api ~= ANTHROPIC and api ~= OPENAI) or bounds.fields(data, allowed) then
        return nil, nil, "pi configuration needs the selected endpoint provider"
    end
    if data.plain_http ~= nil and type(data.plain_http) ~= "boolean" then return nil, nil, "pi plain_http must be a boolean" end
    local url, url_error = shared.endpoint(data.base_url, false, "base_url", data.plain_http == true)
    if not url then return nil, nil, tostring(url_error) end
    if api == ANTHROPIC then
        if options.provider ~= nil and options.provider ~= "anthropic" then
            return nil, nil, "Pi Anthropic endpoints require provider anthropic"
        end
        local model = options.model
        if type(model) == "string" and model:find("/", 1, true) and not model:match("^anthropic/") then
            return nil, nil, "Pi Anthropic endpoints require an Anthropic model"
        end
        local configuration, err = file("bee.pi-config@1", MODELS_PATH, {providers = {anthropic = {baseUrl = url}}}, request.provider_ref)
        if not configuration then return nil, nil, err end
        return {"--provider", "anthropic"}, configuration, nil
    end
    local model = bounds.model(data.model)
    local key = key_environment(data.key_environment)
    if not model then return nil, nil, "Pi OpenAI-compatible endpoints need a model" end
    if not key then return nil, nil, "Pi OpenAI-compatible endpoints need a key environment variable name" end
    if options.provider ~= nil then return nil, nil, "Pi OpenAI-compatible endpoints select their own provider" end
    if options.model ~= nil and options.model ~= model then return nil, nil, "Pi OpenAI-compatible endpoints serve the model " .. model end
    local document: Object = {providers = {[PROVIDER] = {baseUrl = url, api = OPENAI, apiKey = "$" .. key, authHeader = true,
        models = {{id = model}}}}}
    local configuration, err = file("bee.pi-config@2", MODELS_PATH, document, request.provider_ref)
    if not configuration then return nil, nil, err end
    local arguments = {"--provider", PROVIDER}
    if options.model == nil then arguments[#arguments + 1] = "--model"; arguments[#arguments + 1] = model end
    return arguments, configuration, nil
end

local function mcp(gateway: configure_protocol.GatewayInput): (configure_protocol.Configuration?, string?)
    local document: Object = {mcpServers = {bee = {
        url = "http://" .. gateway.endpoint .. "/mcp/" .. gateway.action_id,
        headers = {Authorization = "Bearer ${" .. gateway.token_environment .. "}"},
        exposure = "direct",
    }}}
    return file("bee.pi-mcp@1", MCP_PATH, document, shared.GATEWAY_PROVIDER_REF)
end

local function handle(request: configure_protocol.Request): Object
    local gateway = request.gateway
    if gateway and #gateway.hooks > 0 then return {ok = false, error = "pi has no hook adapter"} end
    local arguments: {string} = {}
    local files: {configure_protocol.Configuration} = {}
    if request.provider_ref or request.provider then
        local selected, configuration, err = models(request)
        if not selected or not configuration then return {ok = false, error = tostring(err)} end
        arguments = selected
        files[#files + 1] = configuration
    end
    if gateway and #gateway.tools > 0 then
        local configuration, err = mcp(gateway)
        if not configuration then return {ok = false, error = tostring(err)} end
        files[#files + 1] = configuration
    end
    return {ok = true, delivery = {arguments = arguments, files = files}}
end
return {handle = universal.configure("pi", {pi = handle})}
