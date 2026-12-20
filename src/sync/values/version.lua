-- MIT. Immutable version descriptors carried by a source-owned sync feed.
-- Descriptors announce available content only.  Selecting or activating a
-- version is deliberately outside bee.sync and belongs to the destination's
-- component owner.
local bounds = require("bounds")
local canonical = require("canonical")
local limits = require("limits")
local hash = require("hash")
local M = {}

M.SCHEMA = "bee.sync-version@1"
M.MAX_MANIFEST_BYTES = 16384
M.MAX_CONTENT_BYTES = 16777216
type Object = {[string]: unknown}
type Descriptor = {schema: string, owner_id: string, feed: string, key: string,
    object_id: string, version_id: string, content_digest: string, manifest_digest: string,
    content_kind: string, total_bytes: integer, manifest: Object, digest: string}

local function digest(value: unknown, maximum_bytes: integer, fallback: string): (string?, string?)
    local encoded, encode_error = canonical.encode(value, maximum_bytes)
    if not encoded then return nil, encode_error or fallback end
    local measured, measure_error = hash.sha256(encoded)
    if not measured then return nil, tostring(measure_error) end
    return measured, nil
end

local function build(owner: unknown, feed: unknown, key: unknown, object_id: unknown, version_id: unknown,
    content_digest: unknown, kind: unknown, total_bytes: unknown, manifest: unknown,
    expected_manifest: string?, expected_digest: string?): (Descriptor?, string?)
    local valid_owner, valid_feed, valid_key = bounds.id(owner), bounds.id(feed), bounds.id(key)
    local valid_object, valid_version, valid_kind = bounds.id(object_id), bounds.id(version_id), bounds.id(kind)
    local valid_content = bounds.digest_hex(content_digest)
    local valid_total = bounds.count(total_bytes, M.MAX_CONTENT_BYTES)
    local valid_manifest = bounds.object(manifest)
    if not valid_owner or not valid_feed or not valid_key or not valid_object or not valid_version or not valid_kind
        or not valid_content or valid_total == nil or not valid_manifest then
        return nil, "version descriptor has invalid fields"
    end
    local manifest_digest, manifest_error = digest(valid_manifest, M.MAX_MANIFEST_BYTES,
        expected_manifest and "version manifest exceeds bound" or "invalid version manifest")
    if not manifest_digest then
        return nil, expected_manifest and "version manifest exceeds bound" or manifest_error
    end
    if expected_manifest and manifest_digest ~= expected_manifest then
        return nil, "version manifest digest does not match"
    end
    local material: Object = {schema = M.SCHEMA, owner_id = valid_owner, feed = valid_feed, key = valid_key,
        object_id = valid_object, version_id = valid_version, content_digest = valid_content,
        manifest_digest = manifest_digest, content_kind = valid_kind, total_bytes = valid_total, manifest = valid_manifest}
    local measured, measure_error = digest(material, limits.MAX_JSON_BYTES, "cannot encode version descriptor")
    if not measured then return nil, measure_error end
    if expected_digest and measured ~= expected_digest then
        return nil, "version descriptor digest does not match"
    end
    return {schema = M.SCHEMA, owner_id = valid_owner, feed = valid_feed, key = valid_key,
        object_id = valid_object, version_id = valid_version, content_digest = valid_content,
        manifest_digest = manifest_digest, content_kind = valid_kind, total_bytes = valid_total,
        manifest = valid_manifest, digest = measured}, nil
end

-- Decode verifies the descriptor's self-measurement but does not trust it as
-- proof that bytes arrived. A receiver verifies content separately before its
-- local state can become available.
function M.decode(raw: unknown): (Descriptor?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "version descriptor must be an object" end
    local unexpected = bounds.fields(value, {"schema", "owner_id", "feed", "key", "object_id", "version_id", "content_digest", "manifest_digest", "content_kind", "total_bytes", "manifest", "digest"})
    if unexpected then return nil, unexpected end
    if value.schema ~= M.SCHEMA then return nil, "unsupported version descriptor schema" end
    local manifest_digest, recorded = bounds.digest_hex(value.manifest_digest), bounds.digest_hex(value.digest)
    if not manifest_digest or not recorded then return nil, "version descriptor has invalid fields" end
    return build(value.owner_id, value.feed, value.key, value.object_id, value.version_id,
        value.content_digest, value.content_kind, value.total_bytes, value.manifest, manifest_digest, recorded)
end

function M.create(owner: string, feed: string, key: string, object_id: string, version_id: string,
    content_digest: string, content_kind: string, total_bytes: integer, manifest: Object): (Descriptor?, string?)
    return build(owner, feed, key, object_id, version_id, content_digest, content_kind, total_bytes, manifest, nil, nil)
end

-- Same identity must always mean the same immutable content.  This is used by
-- replica stores before accepting retries or a later full resnapshot.
function M.same(left: Descriptor, right: Descriptor): boolean
    return left.owner_id == right.owner_id and left.feed == right.feed and left.key == right.key
        and left.digest == right.digest and left.content_digest == right.content_digest
end
return M
