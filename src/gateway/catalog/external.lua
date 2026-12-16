-- SPDX-License-Identifier: MIT
local registry = require("registry")
local bounds = require("bounds")
local surface = require("surface")
local mcp = require("mcp")
local canonical = require("canonical")
local hash = require("hash")
local M = {}
type Configuration = {id: string, digest: string, tools: {string}, surface: {[string]: unknown}, traits: {string}}
function M.current(): (Configuration?, string?)
    local found, err = registry.find({[".kind"] = "registry.entry", ["meta.type"] = "bee.gateway.external_profile"})
    if err or not found or #found ~= 1 then return nil, "external MCP needs one host profile" end
    local entry = bounds.object(found[1])
    local data = entry and bounds.object(entry.data)
    local ref = data and bounds.id(data.gateway_surface)
    local traits = data and bounds.ids(data.pairing_traits, true)
    if not data or bounds.fields(data, {"gateway_surface", "pairing_traits"}) or not ref or not traits or #traits == 0 then return nil, "external MCP profile is invalid" end
    local pinned, pin_error = registry.snapshot()
    if not pinned then return nil, tostring(pin_error) end
    local host, host_error = surface.host(pinned, ref)
    if not host then return nil, host_error end
    local declared: {[string]: unknown} = {tools = {}, traits = {}, base_tools = host.base_tools, active_traits = {}, fixed_context = {}, dynamic_keys = {}, access = host.access}
    local resolved, resolve_error = surface.resolve(declared, pinned)
    if not resolved then return nil, resolve_error end
    local configured, initial, invalid = surface.prepare(resolved, mcp.TOOLS, host.tools)
    if not configured or not initial then return nil, invalid end
    if #configured.base_tools > 0 or #configured.allowed_traits > 0 or #initial.active > 0 then return nil, "external MCP profile requires approval for every tool" end
    if not surface.grant(configured, traits) then return nil, "pairing traits are not requestable" end
    local id = entry and bounds.id(entry.id)
    local encoded, encode_error = canonical.encode(data)
    local digest = encoded and hash.sha256(encoded)
    if not id or not digest then return nil, encode_error or "measure external MCP profile" end
    return {id = id, digest = digest, tools = host.tools, surface = resolved, traits = traits}, nil
end
return M
