-- SPDX-License-Identifier: MIT
-- Cross-machine artifact sharing over Sync feed governance.application_versions.
local base64 = require("base64")
local hash = require("hash")
local bounds = require("bounds")
local artifact = require("artifact")
local sync_store = require("sync_store")
local replicas = require("replicas")
local sync_version = require("sync_version")

local M = {}

M.FEED = "governance.application_versions"
M.CONTENT_KIND = "bee.governance-application-version@2"

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Available = {
    origin: artifact.Origin, title: string, digest: string,
    version_key: string, descriptor_digest: string, feed: string,
}

local function refuse(code: string, message: string, target: string?): Refusal
    return {code = code, target = target, message = message, remedy = "verify sync replication and artifact bytes"}
end

-- Publish an artifact to this node's Sync feed so peers in the hive receive it.
function M.send(node: string, art: artifact.Artifact): (string?, Refusal?)
    local ok, err = artifact.verify(art)
    if not ok then return nil, err end
    local manifest: Object = {
        schema_revision = M.CONTENT_KIND,
        source_workspace = art.origin.component:gsub("^app%.", ""),
        component = art.origin.component,
        artifact_digest = art.digest,
        author = art.origin.maker,
        title = art.title,
    }
    local descriptor, desc_err = sync_version.create(node, M.FEED, art.digest, art.origin.component,
        art.origin.version, art.digest, M.CONTENT_KIND, #art.bytes, manifest)
    if not descriptor then return nil, refuse("INVALID", desc_err or "create version descriptor", art.digest) end
    -- Store bytes durably in replicas before announcing on the Sync feed.
    local replica_store, rerr = replicas.open()
    if not replica_store then return nil, refuse("UNAVAILABLE", tostring(rerr or "open replica store"), node) end
    local held = replicas.slot(replica_store, descriptor.owner_id, descriptor.feed, descriptor.object_id, descriptor.version_id)
    if not held.ok then
        replicas.close(replica_store)
        return nil, refuse(tostring(held.code or "FAILED"), tostring(held.message or "read replica slot"), art.digest)
    end
    local slot_val = bounds.object(held.value)
    for _, existing in ipairs(slot_val and bounds.array(slot_val.keys) or {}) do
        if existing ~= descriptor.key then
            replicas.close(replica_store)
            return nil, refuse("CONFLICT", descriptor.object_id .. " " .. descriptor.version_id .. " already holds other bytes", art.digest)
        end
    end
    local key = {source_owner = descriptor.owner_id, feed = descriptor.feed,
        version_key = descriptor.key, descriptor_digest = descriptor.digest}
    local begun = replicas.begin(replica_store, descriptor, 0)
    if not begun.ok then
        replicas.close(replica_store)
        return nil, refuse(tostring(begun.code or "FAILED"), tostring(begun.message or "begin replica transfer"), art.digest)
    end
    local begun_val = bounds.object(begun.value)
    if not begun_val or begun_val.state ~= "available" then
        local offset = begun_val and bounds.count(begun_val.received_bytes, #art.bytes) or 0
        if offset == nil then
            replicas.close(replica_store)
            return nil, refuse("INTERNAL", "replica progress is malformed", art.digest)
        end
        while offset < #art.bytes do
            local ending = math.min(#art.bytes, offset + replicas.MAX_CHUNK_BYTES)
            local written = replicas.put(replica_store, key, offset, assert(base64.encode(art.bytes:sub(offset + 1, ending))))
            if not written.ok then
                replicas.close(replica_store)
                return nil, refuse(tostring(written.code or "FAILED"), tostring(written.message or "write replica chunk"), art.digest)
            end
            offset = ending
        end
        local finished = replicas.finish(replica_store, key)
        if not finished.ok then
            replicas.close(replica_store)
            return nil, refuse(tostring(finished.code or "FAILED"), tostring(finished.message or "finish replica transfer"), art.digest)
        end
    end
    replicas.close(replica_store)
    local handle, oerr = sync_store.open({owner = node})
    if not handle then return nil, refuse("UNAVAILABLE", tostring(oerr or "open sync store"), node) end
    local slot = assert(hash.sha256(node .. "\0" .. art.origin.component .. "\0" .. art.origin.version))
    local published = sync_store.append(handle, {
        feed = M.FEED,
        event_id = descriptor.digest,
        idempotency_key = descriptor.digest,
        event_type = "application.version.published",
        payload = descriptor,
        projection_key = slot,
        projection_value = descriptor,
        expected_revision = 0,
    })
    sync_store.close(handle)
    if not published or published.ok ~= true then
        return nil, refuse(published and tostring(published.code or "FAILED") or "FAILED",
            published and tostring(published.message or "publish failed") or "publish failed", art.digest)
    end
    return art.digest, nil
end

-- List artifacts shared on governance.application_versions across Sync replicas.
function M.available(_workspace: string): {Available}
    local handle = replicas.open()
    if not handle then return {} end
    local src_res = replicas.sources(handle, M.FEED, 128)
    local src_val = src_res and src_res.ok == true and bounds.object(src_res.value) or nil
    local owners = src_val and bounds.array(src_val.sources, 128) or {}
    local out: {Available} = {}
    for _, raw_owner in ipairs(owners) do
        local owner = bounds.id(raw_owner)
        if owner then
            local listed = replicas.available(handle, owner, M.FEED, 128)
            local val = listed and listed.ok == true and bounds.object(listed.value) or nil
            local rows = val and bounds.array(val.items, 128) or {}
            for _, raw in ipairs(rows) do
                local desc = bounds.object(raw)
                local manifest = desc and bounds.object(desc.manifest) or nil
                if desc and manifest and desc.content_kind == M.CONTENT_KIND
                    and bounds.id(desc.owner_id) and bounds.id(desc.key)
                    and bounds.digest_hex(desc.digest) and bounds.digest_hex(manifest.artifact_digest) then
                    out[#out + 1] = {
                        origin = {
                            node = tostring(desc.owner_id),
                            component = tostring(desc.object_id),
                            version = tostring(desc.version_id),
                            maker = tostring(manifest.author or ""),
                        },
                        title = tostring(manifest.title or manifest.source_workspace or desc.object_id),
                        digest = tostring(manifest.artifact_digest),
                        version_key = tostring(desc.key),
                        descriptor_digest = tostring(desc.digest),
                        feed = M.FEED,
                    }
                end
            end
        end
    end
    replicas.close(handle)
    return out
end

-- Read and verify one replicated artifact from Sync replicas.
function M.read(source_node: string, version_key: string, descriptor_digest: string): (artifact.Artifact?, Refusal?)
    local handle, oerr = replicas.open()
    if not handle then return nil, refuse("UNAVAILABLE", tostring(oerr or "open replicas")) end
    local res = replicas.read(handle, {
        source_owner = source_node, feed = M.FEED,
        version_key = version_key, descriptor_digest = descriptor_digest,
    })
    replicas.close(handle)
    if not res or res.ok ~= true then
        return nil, refuse(res and tostring(res.code or "NOT_FOUND") or "NOT_FOUND",
            res and tostring(res.message or "shared artifact not found") or "shared artifact not found")
    end
    local val = bounds.object(res.value)
    local desc = val and bounds.object(val.descriptor) or nil
    local manifest = desc and bounds.object(desc.manifest) or nil
    local content = val and type(val.content) == "string" and (val.content :: string) or nil
    if not desc or not manifest or not content then
        return nil, refuse("INVALID", "replicated artifact payload is malformed")
    end
    local origin: artifact.Origin = {
        node = tostring(desc.owner_id or source_node),
        component = tostring(manifest.component or desc.object_id or ""),
        version = tostring(desc.version_id or ""),
        maker = tostring(manifest.author or ""),
    }
    return artifact.decode(content, manifest.artifact_digest, origin, type(manifest.title) == "string" and (manifest.title :: string) or nil)
end

return M
