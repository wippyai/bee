-- MIT. Read one exact Hub artifact without publishing or starting its entries.
local hub = require("hub")
local bounds = require("bounds")
local requirements = require("requirements")
local inspection = require("inspection")
local seam = require("seam")
local M = {}
local function client(): typeof(hub)
    return (seam.call("bee.hub.binding.inspect.client") :: typeof(hub)?) or hub
end
local function read(raw: unknown, complete: boolean): (inspection.Inspection?, string?)
    local request, request_error = inspection.decode(raw)
    if not request then return nil, request_error end
    -- Hub authorization uses the caller's exact module grant. No caller-selected
    -- registry, credentials, cache path or stronger scope enters this operation.
    local package, open_error = client().versions.open(request.component, request.version, {timeout = 30})
    if not package then return nil, tostring(open_error) end
    local version, digest = package.version, package.digest
    local entries, entries_error = package:entries({include_data = true})
    local metadata, metadata_error = package:metadata()
    local closed, close_error = package:close()
    if not metadata then return nil, tostring(metadata_error) end
    if entries_error or not entries then return nil, tostring(entries_error) end
    if not closed then return nil, tostring(close_error) end
    if version:gsub("^v", "") ~= request.version:gsub("^v", "") then
        return nil, "Hub returned another package version"
    end
    digest = digest:gsub("^sha256:", "")
    if #digest ~= 64 or not digest:match("^[0-9a-f]+$") then
        return nil, "Hub artifact has no SHA-256 measurement"
    end
    local result, requirement_error = requirements.read(entries, request.parameters)
    if not result then return nil, requirement_error end
    local decoded, decode_error = inspection.entries(entries)
    if not decoded then return nil, decode_error end
    local page = complete and {entries = decoded, next_offset = nil, eof = true}
        or inspection.page(decoded, request.entry_offset, request.entry_limit, request.include_data)
    return {component = request.component, version = version, digest = digest, requirements = result,
        entries = page.entries, next_offset = page.next_offset, eof = page.eof, metadata = bounds.object(metadata)}, nil
end
function M.read(raw: unknown): (inspection.Inspection?, string?)
    return read(raw, false)
end
function M.artifact(component: string, version: string): (inspection.Inspection?, string?)
    return read({component = component, version = version}, true)
end
return M
