-- MIT. Strict public request decoder for the destination-owned replica cache.
-- Transport identity is supplied by Hive; source_owner selects the exact local
-- policy resource and is never inferred from registry metadata.
local bounds = require("bounds")
local version = require("version")
local M = {}

-- RECEIVER is the name of the receiver serving a node's own replica store.
M.RECEIVER = "bee.sync"
M.MAX_CONTENT_BYTES = 16777216
M.MAX_ENCODED_CHUNK_BYTES = 43692
type Object = {[string]: unknown}
type Request = {
    action: string,
    source_owner: string,
    feed: string?,
    version_key: string?,
    descriptor_digest: string?,
    descriptor: version.Descriptor?,
    source_cursor: integer?,
    offset: integer?,
    content_base64: string?,
}

local function decode_key(value: Object): (string?, string?, string?, string?)
    return bounds.id(value.source_owner), bounds.id(value.feed),
        bounds.id(value.version_key), bounds.digest_hex(value.descriptor_digest)
end

function M.decode(raw: unknown): (Request?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "replica request must be an object" end
    local action = value.action
    if action == "begin" then
        local unexpected = bounds.fields(value, {"action", "descriptor", "source_cursor"})
        if unexpected then return nil, unexpected end
        local descriptor, descriptor_error = version.decode(value.descriptor)
        local cursor = bounds.count(value.source_cursor, bounds.MAX_SAFE_INTEGER)
        if not descriptor or cursor == nil then return nil, descriptor_error or "source_cursor is invalid" end
        return {action = "begin", source_owner = descriptor.owner_id, descriptor = descriptor,
            source_cursor = cursor}, nil
    end
    if action == "put" then
        local unexpected = bounds.fields(value, {"action", "source_owner", "feed", "version_key", "descriptor_digest", "offset", "content_base64"})
        if unexpected then return nil, unexpected end
        local owner, feed, key, measured = decode_key(value)
        local offset = bounds.count(value.offset, M.MAX_CONTENT_BYTES)
        if not owner or not feed or not key or not measured or offset == nil
            or type(value.content_base64) ~= "string" or #value.content_base64 > M.MAX_ENCODED_CHUNK_BYTES then
            return nil, "replica chunk request is invalid"
        end
        return {action = "put", source_owner = owner, feed = feed, version_key = key,
            descriptor_digest = measured, offset = offset, content_base64 = value.content_base64}, nil
    end
    if action == "finish" or action == "status" then
        local unexpected = bounds.fields(value, {"action", "source_owner", "feed", "version_key", "descriptor_digest"})
        if unexpected then return nil, unexpected end
        local owner, feed, key, measured = decode_key(value)
        if not owner or not feed or not key or not measured then return nil, "replica identity is invalid" end
        return {action = action, source_owner = owner, feed = feed, version_key = key,
            descriptor_digest = measured}, nil
    end
    return nil, "replica action is unsupported"
end

return M
