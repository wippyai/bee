-- MIT. One immutable application version carried as opaque bee.sync content.
-- Publication is source-owned and destination-independent. Receiving these
-- bytes grants no review, selection, approval, installation or overlay authority.
local json = require("json")
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local artifact = require("artifact")
local version = require("version")

local M = {}
M.SCHEMA = "bee.governance-application-version@2"
M.KEY_SCHEMA = "bee.governance-application-version-key@2"
M.SLOT_SCHEMA = "bee.governance-application-version-slot@1"
M.FEED = "governance.application_versions"
M.CONTENT_KIND = M.SCHEMA
M.MAX_BYTES = 393216
M.MAX_AUTHOR = 80

type Descriptor = version.Descriptor
type Blob = {bytes: string, digest: string}
-- author is the person-facing name of the agent that made the version, when known.
type Envelope = {schema_revision: string, source_node: string,
    source_workspace: string, component: string, version: string, author: string?, artifact: Blob}
type Delivery = {value: Envelope, bytes: string, digest: string,
    manifest: {[string]: unknown}, key: string, slot: string}

local sha = bounds.digest_hex

local function blob(raw: unknown): (Blob?, string?)
    local value = bounds.object(raw)
    local bytes_value = value and value.bytes
    if not value then return nil, "artifact must be an object" end
    local extra = bounds.fields(value, {"bytes", "digest"})
    if extra then return nil, "artifact: " .. extra end
    if type(bytes_value) ~= "string" then return nil, "artifact bytes exceed bound" end
    if #bytes_value == 0 then return nil, "artifact bytes exceed bound" end
    if #bytes_value > artifact.MAX_BYTES then return nil, "artifact bytes exceed bound" end
    local digest = sha(value.digest)
    if not digest then return nil, "artifact digest is malformed" end
    local bytes: string = bytes_value
    local measured, measure_error = hash.sha256(bytes)
    if not measured then return nil, "artifact digest does not match bytes" end
    if measure_error then return nil, "artifact digest does not match bytes" end
    if measured ~= digest then return nil, "artifact digest does not match bytes" end
    local _, decode_error = artifact.decode(bytes, digest)
    if decode_error then return nil, "artifact: " .. tostring(decode_error) end
    return {bytes = bytes, digest = digest}, nil
end

local function decode_envelope(raw: unknown): (Envelope?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "application version must be an object" end
    local extra = bounds.fields(value, {"schema_revision", "source_node", "source_workspace",
        "component", "version", "author", "artifact"})
    if extra then return nil, "application version: " .. extra end
    local author = bounds.line(value.author, M.MAX_AUTHOR)
    if value.author ~= nil and not author then return nil, "application version author must be one short line" end
    local source_node = bounds.id(value.source_node)
    local source_workspace = bounds.id(value.source_workspace)
    local component = bounds.text(value.component, 160)
    local selected_version = bounds.id(value.version)
    local artifact_blob, artifact_error = blob(value.artifact)
    if value.schema_revision ~= M.SCHEMA then return nil, artifact_error or "application version identity is malformed" end
    if not source_node then return nil, artifact_error or "application version identity is malformed" end
    if not source_workspace then return nil, artifact_error or "application version identity is malformed" end
    if not component then return nil, artifact_error or "application version identity is malformed" end
    if component == "" then return nil, artifact_error or "application version identity is malformed" end
    if not selected_version then return nil, artifact_error or "application version identity is malformed" end
    if not artifact_blob then return nil, artifact_error or "application version identity is malformed" end
    return {schema_revision = M.SCHEMA, source_node = source_node,
        source_workspace = source_workspace, component = component,
        version = selected_version, author = author, artifact = artifact_blob}, nil
end

local function key(value: Envelope): (string?, string?)
    local material, encode_error = canonical.encode({schema_revision = M.KEY_SCHEMA,
        source_node = value.source_node, component = value.component, version = value.version,
        artifact_digest = value.artifact.digest})
    if not material then return nil, encode_error or "cannot encode application version key" end
    local measured, measure_error = hash.sha256(material)
    if not measured then return nil, tostring(measure_error) end
    return measured, nil
end

local function slot(value: Envelope): (string?, string?)
    local material, encode_error = canonical.encode({schema_revision = M.SLOT_SCHEMA,
        source_node = value.source_node, component = value.component, version = value.version})
    if not material then return nil, encode_error or "cannot encode application version slot" end
    local measured, measure_error = hash.sha256(material)
    if not measured then return nil, tostring(measure_error) end
    return measured, nil
end

local function finish(value: Envelope, bytes: string, digest: string): (Delivery?, string?)
    local version_key, key_error = key(value)
    if not version_key then return nil, key_error end
    local version_slot, slot_error = slot(value)
    if not version_slot then return nil, slot_error end
    local manifest: {[string]: unknown} = {schema_revision = M.SCHEMA,
        source_workspace = value.source_workspace, component = value.component,
        artifact_digest = value.artifact.digest}
    if value.author then manifest.author = value.author end
    local declared = artifact.decode(value.artifact.bytes, value.artifact.digest)
    local title = declared and artifact.title(declared)
    if title then manifest.title = title end
    return {value = value, bytes = bytes, digest = digest, manifest = manifest,
        key = version_key, slot = version_slot}, nil
end

function M.create(raw: unknown): (Delivery?, string?)
    local value, value_error = decode_envelope(raw)
    if not value then return nil, value_error end
    local bytes, encode_error = canonical.encode(value, M.MAX_BYTES)
    if not bytes then return nil, encode_error or "application version exceeds bound" end
    if #bytes > M.MAX_BYTES then return nil, encode_error or "application version exceeds bound" end
    local digest, digest_error = hash.sha256(bytes)
    if not digest then return nil, tostring(digest_error) end
    return finish(value, bytes, digest)
end

function M.decode(bytes_raw: unknown, digest_raw: unknown): (Delivery?, string?)
    if type(bytes_raw) ~= "string" then return nil, "application version bytes exceed bound" end
    if #bytes_raw == 0 then return nil, "application version bytes exceed bound" end
    if #bytes_raw > M.MAX_BYTES then return nil, "application version bytes exceed bound" end
    local digest = sha(digest_raw)
    if not digest then return nil, "application version digest is malformed" end
    local bytes: string = bytes_raw
    local measured, measure_error = hash.sha256(bytes)
    if not measured then return nil, "application version digest does not match bytes" end
    if measure_error then return nil, "application version digest does not match bytes" end
    if measured ~= digest then return nil, "application version digest does not match bytes" end
    local decoded, decode_error = json.decode(bytes)
    if decode_error then return nil, "application version bytes are not JSON" end
    local value, value_error = decode_envelope(decoded)
    if not value then return nil, value_error end
    local canonical_bytes, encode_error = canonical.encode(value, M.MAX_BYTES)
    if not canonical_bytes then return nil, encode_error or "application version bytes are not canonical" end
    if canonical_bytes ~= bytes then return nil, encode_error or "application version bytes are not canonical" end
    return finish(value, bytes, digest)
end

function M.descriptor(delivery: Delivery): (version.Descriptor?, string?)
    return version.create(delivery.value.source_node, M.FEED, delivery.key,
        delivery.value.component, delivery.value.version, delivery.digest,
        M.CONTENT_KIND, #delivery.bytes, delivery.manifest)
end

function M.verify_descriptor(raw: unknown, delivery: Delivery): (version.Descriptor?, string?)
    local descriptor, descriptor_error = version.decode(raw)
    if not descriptor then return nil, descriptor_error end
    -- A descriptor made before manifests carried titles names none.
    local expected: {[string]: unknown} = delivery.manifest
    if descriptor.manifest.title == nil and expected.title ~= nil then
        expected = {}
        for field, value in pairs(delivery.manifest) do
            if field ~= "title" then expected[field] = value end
        end
    end
    local expected_manifest = canonical.encode(expected)
    local actual_manifest = canonical.encode(descriptor.manifest)
    if descriptor.owner_id ~= delivery.value.source_node then return nil, "sync descriptor does not identify this application version" end
    if descriptor.feed ~= M.FEED then return nil, "sync descriptor does not identify this application version" end
    if descriptor.key ~= delivery.key then return nil, "sync descriptor does not identify this application version" end
    if descriptor.object_id ~= delivery.value.component then return nil, "sync descriptor does not identify this application version" end
    if descriptor.version_id ~= delivery.value.version then return nil, "sync descriptor does not identify this application version" end
    if descriptor.content_kind ~= M.CONTENT_KIND then return nil, "sync descriptor does not identify this application version" end
    if descriptor.content_digest ~= delivery.digest then return nil, "sync descriptor does not identify this application version" end
    if descriptor.total_bytes ~= #delivery.bytes then return nil, "sync descriptor does not identify this application version" end
    if not expected_manifest then return nil, "sync descriptor does not identify this application version" end
    if expected_manifest ~= actual_manifest then return nil, "sync descriptor does not identify this application version" end
    return descriptor, nil
end

return M
