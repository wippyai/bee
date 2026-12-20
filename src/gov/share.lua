-- SPDX-License-Identifier: MIT
-- Cross-machine artifact sharing over Sync feed governance.application_versions.
local base64 = require("base64")
local bounds = require("bounds")
local artifact = require("artifact")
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

-- Publish an artifact to this node's Sync replica feed so peers in the hive receive it.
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
    local version_key = art.digest
    local desc, derr = sync_version.create(node, M.FEED, version_key, art.origin.component,
        art.origin.version, art.digest, M.CONTENT_KIND, #art.bytes, manifest)
    if not desc then return nil, refuse("INVALID", derr or "create version descriptor", art.digest) end
    local handle, oerr = replicas.open()
    if not handle then return nil, refuse("UNAVAILABLE", tostring(oerr or "open replicas"), node) end
    local began = replicas.begin(handle, desc, 0)
    if not began or began.ok ~= true then
        replicas.close(handle)
        return nil, refuse(began and tostring(began.code or "FAILED") or "FAILED",
            began and tostring(began.message or "begin replica transfer failed") or "begin replica transfer failed", art.digest)
    end
    local began_val = bounds.object(began.value)
    if began_val and began_val.state == "available" then
        replicas.close(handle)
        return art.digest, nil
    end
    local key = {source_owner = node, feed = M.FEED, version_key = version_key, descriptor_digest = desc.digest}
    local offset = 0
    local total = #art.bytes
    while offset < total or (offset == 0 and total == 0) do
        local chunk = art.bytes:sub(offset + 1, offset + replicas.MAX_CHUNK_BYTES)
        local encoded, eerr = base64.encode(chunk)
        if not encoded or eerr then
            replicas.close(handle)
            return nil, refuse("INVALID", tostring(eerr or "encode artifact chunk"), art.digest)
        end
        local put_res = replicas.put(handle, key, offset, encoded)
        if not put_res or put_res.ok ~= true then
            replicas.close(handle)
            return nil, refuse(put_res and tostring(put_res.code or "FAILED") or "FAILED",
                put_res and tostring(put_res.message or "store artifact chunk failed") or "store artifact chunk failed", art.digest)
        end
        offset = offset + #chunk
        if total == 0 then break end
    end
    local done = replicas.finish(handle, key)
    replicas.close(handle)
    if not done or done.ok ~= true then
        return nil, refuse(done and tostring(done.code or "FAILED") or "FAILED",
            done and tostring(done.message or "finish replica transfer failed") or "finish replica transfer failed", art.digest)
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
