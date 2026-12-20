-- SPDX-License-Identifier: MIT
-- Caller-owned overlay authoring, bounded workspace source reading, MCP
-- overlay/delivery schemas, and author.freeze(workspace, overlay, revision).
local sql = require("sql")
local fs = require("fs")
local funcs = require("funcs")
local security = require("security")
local system = require("system")
local time = require("time")
local json = require("json")
local hash = require("hash")
local base64 = require("base64")
local registry = require("registry")
local bounds = require("bounds")
local canonical = require("canonical")
local transaction = require("transaction")
local artifact = require("artifact")
local store = require("store")
local guide = require("guide")

local M = {}

M.MAX_FILE_BYTES = 4194304
M.MAX_READ_LIMIT = 16384
M.MAX_FILES = 128

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Operation = "create" | "put" | "append" | "remove" | "list" | "read" | "freeze" | "guide" | "source"
type Request = {
    operation: Operation, workspace_id: string, expected_revision: integer?,
    idempotency_key: string?, path: string?, content: string?, snapshot_digest: string?,
    offset: integer?, limit: integer?, result_digest: string?, owned: boolean?,
    section: string?, include_example: boolean?,
}

local MISSING_ARTIFACT_REMEDY = "freeze an overlay that holds entries.json, a JSON list of complete "
    .. "registry entries; read the overlay tool's guide operation for this destination's contract "
    .. "and one minimal example"

local function refuse(code: string, message: string, target: string?, remedy: string?): Refusal
    return {code = code, target = target, message = message, remedy = remedy or "check overlay revision and file contents"}
end

local function now_ms(): integer
    return math.floor(time.now():unix_nano() / 1000000)
end

local function valid_path(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > 240 or value:find("%c")
        or value:find(":", 1, true) or value:find("\\", 1, true) then return nil end
    for seg in (value .. "/"):gmatch("([^/]*)/") do
        if seg == "" or seg == "." or seg == ".." then return nil end
    end
    return value
end

-- MCP input schemas for overlay and delivery tools (keeps exact MCP tool shapes).
function M.overlay_schema(text_bound: integer, base64_bound: integer): Object
    local identity = {type = "string", minLength = 1, maxLength = 160}
    return {
        type = "object", additionalProperties = false, required = {"operation"},
        properties = {
            operation = {type = "string", enum = {"guide", "source", "create", "list", "read", "put", "append", "remove", "freeze"}},
            overlay_id = identity,
            expected_revision = {type = "integer", minimum = 0, maximum = 9007199254740990},
            idempotency_key = identity,
            path = {type = "string", minLength = 1, maxLength = 240},
            offset = {type = "integer", minimum = 0, maximum = M.MAX_FILE_BYTES},
            limit = {type = "integer", minimum = 1, maximum = M.MAX_READ_LIMIT},
            result_digest = {type = "string", pattern = "^[0-9a-f]{64}$"},
            content = {type = "string", maxLength = text_bound},
            content_base64 = {type = "string", maxLength = base64_bound},
            snapshot_digest = {type = "string", pattern = "^[0-9a-f]{64}$"},
            section = {type = "string", pattern = "^[a-z0-9_-]+$", maxLength = 64},
            include_example = {type = "boolean"},
        },
    }
end

function M.delivery_schema(): Object
    local identity = {type = "string", minLength = 1, maxLength = 160}
    return {
        type = "object", additionalProperties = false, required = {"operation", "source_overlay_id", "version"},
        properties = {
            operation = {type = "string", enum = {"request", "status", "preflight"}},
            workspace_id = identity,
            source_overlay_id = identity,
            version = identity,
            snapshot_digest = {type = "string", pattern = "^[0-9a-f]{64}$"},
            source_node = identity,
            intent_id = identity,
        },
    }
end

function M.decode(raw: unknown): (Request?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "request must be an object" end
    local op = value.operation
    if op ~= "create" and op ~= "put" and op ~= "append" and op ~= "remove" and op ~= "list"
        and op ~= "read" and op ~= "freeze" and op ~= "guide" and op ~= "source" then
        return nil, "unknown workspace operation"
    end
    local operation: Operation = op
    if op == "guide" then
        local extra = bounds.fields(value, {"operation", "workspace_id", "section", "include_example"})
        if extra then return nil, extra end
        local req: Request = {operation = "guide", workspace_id = ""}
        if value.section ~= nil then
            local s = bounds.line(value.section, 64)
            if not s or not s:match("^[a-z0-9_%-]+$") then return nil, "invalid guide section" end
            req.section = s
        end
        if value.include_example ~= nil then
            if type(value.include_example) ~= "boolean" then return nil, "include_example must be a boolean" end
            req.include_example = value.include_example
        end
        return req, nil
    end
    if op == "source" then
        local extra = bounds.fields(value, {"operation", "workspace_id", "path", "offset", "limit"})
        if extra then return nil, extra end
        if value.workspace_id ~= nil and value.workspace_id ~= "" then return nil, "source names no overlay_id" end
        local sp = value.path
        local sel = valid_path(sp)
        if type(sp) == "string" and (sp :: string):sub(1, 1) == "/" and valid_path((sp :: string):sub(2)) then sel = sp :: string end
        local offset = value.offset == nil and 0 or bounds.count(value.offset)
        local limit = value.limit == nil and M.MAX_READ_LIMIT or bounds.count(value.limit)
        if not sel or not offset or offset > M.MAX_FILE_BYTES or not limit or limit < 1 or limit > M.MAX_READ_LIMIT then
            return nil, "source needs a canonical path and bounded file window"
        end
        return {operation = "source", workspace_id = "", path = sel, offset = offset, limit = limit}, nil
    end
    local allowed: {string} = {"operation", "workspace_id"}
    if op == "list" then allowed[#allowed + 1] = "owned" end
    if op == "list" or op == "read" then allowed[#allowed + 1] = "snapshot_digest" end
    if op == "read" then allowed[#allowed + 1] = "offset"; allowed[#allowed + 1] = "limit" end
    if op ~= "list" and op ~= "read" then allowed[#allowed + 1] = "expected_revision"; allowed[#allowed + 1] = "idempotency_key" end
    if op == "put" or op == "append" or op == "remove" or op == "read" then allowed[#allowed + 1] = "path" end
    if op == "put" or op == "append" then allowed[#allowed + 1] = "content"; allowed[#allowed + 1] = "content_base64"; allowed[#allowed + 1] = "result_digest" end
    if op == "append" then allowed[#allowed + 1] = "offset" end
    local extra = bounds.fields(value, allowed)
    if extra then return nil, extra end
    local owned = op == "list" and value.owned == true and value.workspace_id == ""
    if value.owned ~= nil and not owned then return nil, "owned listing cannot name a workspace" end
    local identity = owned and "" or bounds.id(value.workspace_id)
    if identity == nil then return nil, "workspace_id must be a bounded identifier" end
    local req: Request = {operation = operation, workspace_id = identity, owned = owned or nil}
    if value.snapshot_digest ~= nil then
        local d = bounds.digest_hex(value.snapshot_digest)
        if not d then return nil, "snapshot_digest must be a lowercase SHA-256" end
        req.snapshot_digest = d
    end
    if op == "read" then
        local offset = value.offset == nil and 0 or bounds.count(value.offset)
        local limit = value.limit == nil and M.MAX_READ_LIMIT or bounds.count(value.limit)
        if not offset or offset > M.MAX_FILE_BYTES or not limit or limit < 1 or limit > M.MAX_READ_LIMIT then
            return nil, "read offset or limit out of bounds"
        end
        req.offset, req.limit = offset, limit
    end
    if op ~= "list" and op ~= "read" then
        local rev, key = bounds.count(value.expected_revision), bounds.id(value.idempotency_key)
        if not rev or rev >= 9007199254740991 or not key then return nil, "expected_revision and idempotency_key are required" end
        if op == "create" and rev ~= 0 then return nil, "create requires expected_revision zero" end
        req.expected_revision, req.idempotency_key = rev, key
    end
    if op == "put" or op == "append" or op == "remove" or op == "read" then
        local p = valid_path(value.path)
        if not p then return nil, "path must be a canonical relative path of at most 240 bytes" end
        req.path = p
    end
    if op == "put" or op == "append" then
        if value.result_digest ~= nil then
            local rd = bounds.digest_hex(value.result_digest)
            if not rd then return nil, "result_digest must be a lowercase SHA-256" end
            req.result_digest = rd
        end
        if op == "append" then
            local off = bounds.count(value.offset)
            if not off or off > M.MAX_FILE_BYTES then return nil, "append requires a file offset" end
            req.offset = off
        end
        if (value.content == nil) == (value.content_base64 == nil) then return nil, "provide exactly one of content or content_base64" end
        if value.content ~= nil then
            if type(value.content) ~= "string" or #(value.content :: string) > M.MAX_FILE_BYTES or (op == "append" and #(value.content :: string) == 0) then
                return nil, "content exceeds bound or is empty"
            end
            req.content = value.content :: string
        else
            local enc = value.content_base64
            if type(enc) ~= "string" or #(enc :: string) > 5592408 then return nil, "content_base64 exceeds bound" end
            local dec, derr = base64.decode(enc :: string)
            if not dec or derr or #dec > M.MAX_FILE_BYTES or (op == "append" and #dec == 0) then return nil, "invalid base64 content" end
            if base64.encode(dec) ~= enc then return nil, "content_base64 must be canonical padded base64" end
            req.content = dec
        end
    end
    return req, nil
end

-- Workspace source file reading (refuses private/credential paths).
function M.source_path(folder_raw: unknown, path_raw: unknown): (string?, string?, string?)
    local folder = bounds.object(folder_raw)
    local root = folder and bounds.id(folder.root_ref) or nil
    local dir = folder and folder.directory or nil
    if not root or type(dir) ~= "string" or folder.subpath ~= "" then
        return nil, nil, "source requires a workspace with its own admitted filesystem root"
    end
    if type(path_raw) ~= "string" then return nil, nil, "source path is missing" end
    local path = path_raw :: string
    if path:sub(1, 1) == "/" then
        local pfx = (dir :: string):gsub("/+$", "") .. "/"
        if (dir :: string):sub(1, 1) ~= "/" or path:sub(1, #pfx) ~= pfx then
            return nil, nil, "source path is outside the literal filesystem root"
        end
        path = path:sub(#pfx + 1)
    end
    local rel = bounds.subpath(path, 240)
    if not rel or rel == "" or rel ~= path then return nil, nil, "source path is not canonical" end
    for seg in path:gmatch("[^/]+") do
        local low = seg:lower()
        if seg:sub(1, 1) == "." or low:find("credential", 1, true) or low == "auth.json"
            or low == "secrets" or low:match("%.pem$") or low:match("%.key$") then
            return nil, nil, "source path is private"
        end
    end
    return root, path, nil
end

function M.source_read_with(reader: (string, string, integer, integer) -> (string?, string?), folder: unknown, req: Request): transaction.Result
    local root, path, invalid = M.source_path(folder, req.path)
    if not root or not path then return transaction.failure("DENIED", invalid or "source path denied") end
    local offset, limit = req.offset or 0, req.limit or M.MAX_READ_LIMIT
    local bytes, rerr = reader(root, path, offset, limit + 1)
    if rerr then return transaction.failure("UNAVAILABLE", tostring(rerr)) end
    local raw_bytes = bytes or ""
    local content = raw_bytes:sub(1, limit)
    return transaction.success({
        path = path, offset = offset, content_base64 = assert(base64.encode(content)),
        window_digest = assert(hash.sha256(content)), next_offset = offset + #content, eof = #raw_bytes <= limit,
    }, false)
end

function M.source_read(folder: unknown, req: Request): transaction.Result
    return M.source_read_with(function(root: string, path: string, offset: integer, count: integer): (string?, string?)
        local vol, verr = fs.get(root)
        if not vol then return nil, tostring(verr or "source volume unavailable") end
        local file, oerr = vol:open(path, "r")
        if not file then return nil, tostring(oerr or "source file unavailable") end
        local pos, serr = file:seek("set", offset)
        if not pos then file:close(); return nil, tostring(serr) end
        local bytes, rerr = file:read(count)
        file:close()
        if rerr and rerr:kind() ~= errors.NOT_FOUND then return nil, tostring(rerr) end
        return bytes or "", nil
    end, folder, req)
end

-- Build Artifact from staged overlay files (entries.json + optional Lua files).
local function build_artifact_from_files(files: {[string]: string}, overlay: string, node: string, version: string, maker: string): (artifact.Artifact?, Refusal?)
    local entries_raw = files["entries.json"]
    if not entries_raw then return nil, refuse("MISSING_ARTIFACT", "the frozen overlay holds no entries.json", overlay, MISSING_ARTIFACT_REMEDY) end
    local ok, decoded = pcall(json.decode, entries_raw)
    if not ok or type(decoded) ~= "table" then return nil, refuse("INVALID", "entries.json must be a JSON array of registry entries", overlay) end
    local entries: {artifact.Entry} = {}
    for idx, raw in ipairs(decoded :: {unknown}) do
        local item = bounds.object(raw)
        if not item then return nil, refuse("INVALID", "entries.json[" .. tostring(idx) .. "] must be an object", overlay) end
        local data = bounds.object(item.data) or {}
        if type(data.source) == "string" and (data.source :: string):sub(1, 7) == "file://" then
            local rel = (data.source :: string):sub(8)
            local src = files[rel]
            if not src then return nil, refuse("INVALID", "entries.json references missing file " .. rel, tostring(item.id)) end
            data.source = src
        end
        entries[idx] = {id = tostring(item.id or ""), kind = tostring(item.kind or ""), meta = bounds.object(item.meta) or {}, data = data}
    end
    local comp = overlay:sub(1, 7) == "driver." and ("bee." .. overlay) or ("app." .. overlay)
    return artifact.create(entries, {node = node, component = comp, version = version, maker = maker})
end

-- Public contract: author.freeze(workspace, overlay, revision) -> Artifact | Refusal.
function M.freeze(workspace: string, overlay: string, revision: integer, opts: {owner_id: string?, node: string?, version: string?}?): (artifact.Artifact?, Refusal?)
    local cfg = opts or {}
    local owner_id = cfg.owner_id or (security.actor() and security.actor():id()) or "local"
    local node = cfg.node or system.node.id() or "local"
    local db, err = store.open()
    if not db then return nil, err end
    local ov_rows, qerr = db:query(
        "SELECT revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ?",
        {workspace, owner_id, overlay})
    if qerr then db:release(); return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if not ov_rows or #ov_rows == 0 then db:release(); return nil, refuse("NOT_FOUND", "overlay not found", overlay) end
    local cur_rev = math.floor(tonumber(ov_rows[1].revision) or 0)
    if cur_rev ~= revision then db:release(); return nil, refuse("CONFLICT", "overlay revision mismatch", overlay) end
    local file_rows, ferr = db:query(
        "SELECT path, content_base64 FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? ORDER BY path ASC",
        {workspace, owner_id, overlay})
    if ferr then db:release(); return nil, refuse("UNAVAILABLE", tostring(ferr)) end
    local files: {[string]: string} = {}
    for _, r in ipairs(file_rows or {}) do
        files[tostring(r.path)] = assert(base64.decode(tostring(r.content_base64)))
    end
    local art, aerr = build_artifact_from_files(files, overlay, node, cfg.version or ("0.0." .. tostring(cur_rev)), owner_id)
    if not art then db:release(); return nil, aerr end
    local _, ierr = db:execute(
        "INSERT OR IGNORE INTO gov_staging_snapshots(workspace_id, owner_id, overlay_id, revision, digest, artifact_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
        {workspace, owner_id, overlay, cur_rev, art.digest, art.bytes, now_ms()})
    db:release()
    if ierr then return nil, refuse("UNAVAILABLE", tostring(ierr)) end
    return art, nil
end

function M.load_snapshot(workspace: string, owner_id: string, overlay: string, digest: string, node: string, version: string): (artifact.Artifact?, Refusal?)
    local db, err = store.open()
    if not db then return nil, err end
    local rows, qerr = db:query(
        "SELECT artifact_bytes FROM gov_staging_snapshots WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND digest = ?",
        {workspace, owner_id, overlay, digest})
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if not rows or #rows == 0 then return nil, refuse("NOT_FOUND", "frozen snapshot not found for this caller and overlay", digest) end
    local bytes = tostring(rows[1].artifact_bytes)
    if bytes == "" then return nil, refuse("MISSING_ARTIFACT", "the frozen overlay holds no entries.json", overlay, MISSING_ARTIFACT_REMEDY) end
    local comp = overlay:sub(1, 7) == "driver." and ("bee." .. overlay) or ("app." .. overlay)
    return artifact.decode(bytes, digest, {node = node, component = comp, version = version, maker = owner_id})
end

-- Execute a decoded overlay authoring request against gov_staging_* tables.
function M.execute(workspace: string, owner_id: string, req: Request): transaction.Result
    if req.operation == "guide" then
        return transaction.success(guide.read(req.section, req.include_example), false)
    end
    if req.operation == "source" then
        local ref = registry.get("bee.gov:workspace_folder_read_ref")
        local target = ref and type((ref :: Object).resource_ref) == "string" and ((ref :: Object).resource_ref :: string) or "bee.node.binding:read"
        local raw = funcs.call(target, {workspace_id = workspace})
        local rep = bounds.object(raw)
        local folder = rep and rep.ok == true and bounds.object(rep.value) and (bounds.object(rep.value) :: Object).folder or nil
        return M.source_read(folder, req)
    end
    local db, derr = store.open()
    if not db then return transaction.failure("UNAVAILABLE", derr and derr.message or "database unavailable") end
    local overlay = req.workspace_id
    if req.operation == "list" and req.owned then
        local rows, qerr = db:query("SELECT overlay_id, revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? ORDER BY overlay_id ASC", {workspace, owner_id})
        db:release()
        if qerr then return transaction.failure("UNAVAILABLE", tostring(qerr)) end
        local list: {Object} = {}
        for _, r in ipairs(rows or {}) do list[#list + 1] = {overlay_id = tostring(r.overlay_id), revision = math.floor(tonumber(r.revision) or 0)} end
        return transaction.success({overlays = list}, false)
    end

    -- Check idempotency replay for write operations.
    if req.idempotency_key then
        local idem = db:query("SELECT operation, result_json FROM gov_staging_idempotency WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND key = ?",
            {workspace, owner_id, overlay, req.idempotency_key})
        if idem and #idem > 0 then
            db:release()
            if tostring(idem[1].operation) ~= req.operation then
                return transaction.failure("CONFLICT", "idempotency_key was used for another operation")
            end
            return transaction.success(json.decode(tostring(idem[1].result_json)), true)
        end
    end

    local ov_rows = db:query("SELECT revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ?", {workspace, owner_id, overlay})
    local exists = ov_rows ~= nil and #ov_rows > 0
    local cur_rev = exists and math.floor(tonumber(ov_rows[1].revision) or 0) or 0

    if req.operation == "create" then
        if exists then db:release(); return transaction.failure("CONFLICT", "overlay already exists") end
        db:execute("INSERT INTO gov_staging_overlays(workspace_id, owner_id, overlay_id, revision, updated_at) VALUES (?, ?, ?, 1, ?)",
            {workspace, owner_id, overlay, now_ms()})
        local val = {overlay_id = overlay, revision = 1}
        db:execute("INSERT INTO gov_staging_idempotency(workspace_id, owner_id, overlay_id, key, operation, result_json) VALUES (?, ?, ?, ?, ?, ?)",
            {workspace, owner_id, overlay, req.idempotency_key, "create", assert(json.encode(val))})
        db:release()
        return transaction.success(val, false)
    end
    if not exists then db:release(); return transaction.failure("NOT_FOUND", "overlay not found") end

    if req.operation == "list" then
        local rows = db:query("SELECT path, digest, size_bytes FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? ORDER BY path ASC",
            {workspace, owner_id, overlay})
        db:release()
        local files: {Object} = {}
        for _, r in ipairs(rows or {}) do
            files[#files + 1] = {path = tostring(r.path), digest = tostring(r.digest), size_bytes = math.floor(tonumber(r.size_bytes) or 0)}
        end
        return transaction.success({overlay_id = overlay, revision = cur_rev, files = files}, false)
    end
    if req.operation == "read" then
        local rows = db:query("SELECT content_base64, digest, size_bytes FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND path = ?",
            {workspace, owner_id, overlay, req.path})
        db:release()
        if not rows or #rows == 0 then return transaction.failure("NOT_FOUND", "file not found") end
        local raw_bytes = assert(base64.decode(tostring(rows[1].content_base64)))
        local off, lim = req.offset or 0, req.limit or M.MAX_READ_LIMIT
        local chunk = raw_bytes:sub(off + 1, off + lim)
        return transaction.success({
            path = req.path, offset = off, content_base64 = assert(base64.encode(chunk)),
            digest = tostring(rows[1].digest), next_offset = off + #chunk, eof = (off + #chunk) >= #raw_bytes,
        }, false)
    end

    if req.expected_revision ~= cur_rev then
        db:release()
        return transaction.failure("CONFLICT", "expected_revision " .. tostring(req.expected_revision) .. " does not match " .. tostring(cur_rev))
    end
    if req.operation == "freeze" then
        db:release()
        local art, ferr = M.freeze(workspace, overlay, cur_rev, {owner_id = owner_id})
        local digest: string? = art and art.digest or nil
        if not art and ferr and ferr.code == "MISSING_ARTIFACT" then
            local raw_db = store.open()
            if raw_db then
                local file_rows = raw_db:query(
                    "SELECT path, digest, size_bytes FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? ORDER BY path ASC",
                    {workspace, owner_id, overlay})
                local manifest: {Object} = {}
                for _, r in ipairs(file_rows or {}) do
                    manifest[#manifest + 1] = {path = tostring(r.path), digest = tostring(r.digest), size_bytes = math.floor(tonumber(r.size_bytes) or 0)}
                end
                local raw_digest = assert(hash.sha256(assert(canonical.encode(manifest))))
                raw_db:execute(
                    "INSERT OR IGNORE INTO gov_staging_snapshots(workspace_id, owner_id, overlay_id, revision, digest, artifact_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    {workspace, owner_id, overlay, cur_rev, raw_digest, "", now_ms()})
                raw_db:release()
                digest = raw_digest
            end
        end
        if not digest then
            return transaction.failure(ferr and ferr.code or "INVALID", ferr and ferr.message or "freeze failed",
                ferr and {target = ferr.target, remedy = ferr.remedy} or nil)
        end
        local val = {overlay_id = overlay, revision = cur_rev, digest = digest, snapshot_digest = digest}
        local db2 = store.open()
        if db2 then
            db2:execute("INSERT OR IGNORE INTO gov_staging_idempotency(workspace_id, owner_id, overlay_id, key, operation, result_json) VALUES (?, ?, ?, ?, ?, ?)",
                {workspace, owner_id, overlay, req.idempotency_key, "freeze", assert(json.encode(val))})
            db2:release()
        end
        return transaction.success(val, false)
    end

    local next_rev = cur_rev + 1
    local val: Object = {overlay_id = overlay, revision = next_rev, path = req.path}
    if req.operation == "remove" then
        db:execute("DELETE FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND path = ?",
            {workspace, owner_id, overlay, req.path})
    else
        local content = req.content or ""
        if req.operation == "append" then
            local cur_rows = db:query("SELECT content_base64 FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND path = ?",
                {workspace, owner_id, overlay, req.path})
            if not cur_rows or #cur_rows == 0 then db:release(); return transaction.failure("NOT_FOUND", "file not found for append") end
            local prev = assert(base64.decode(tostring(cur_rows[1].content_base64)))
            if #prev ~= req.offset then db:release(); return transaction.failure("CONFLICT", "append offset does not match current file size") end
            content = prev .. content
            if #content > M.MAX_FILE_BYTES then db:release(); return transaction.failure("INVALID", "file exceeds 4 MiB bound") end
        end
        local dig = assert(hash.sha256(content))
        if req.result_digest and req.result_digest ~= dig then
            db:release(); return transaction.failure("CONFLICT", "result_digest does not match resulting file digest")
        end
        db:execute(
            "INSERT INTO gov_staging_files(workspace_id, owner_id, overlay_id, path, content_base64, digest, size_bytes) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(workspace_id, owner_id, overlay_id, path) DO UPDATE SET content_base64 = excluded.content_base64, digest = excluded.digest, size_bytes = excluded.size_bytes",
            {workspace, owner_id, overlay, req.path, assert(base64.encode(content)), dig, #content})
        val.digest, val.size_bytes = dig, #content
    end
    db:execute("UPDATE gov_staging_overlays SET revision = ?, updated_at = ? WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ?",
        {next_rev, now_ms(), workspace, owner_id, overlay})
    db:execute("INSERT INTO gov_staging_idempotency(workspace_id, owner_id, overlay_id, key, operation, result_json) VALUES (?, ?, ?, ?, ?, ?)",
        {workspace, owner_id, overlay, req.idempotency_key, req.operation, assert(json.encode(val))})
    db:release()
    return transaction.success(val, false)
end

function M.decode_overlay(raw: unknown): (Request?, string?)
    local obj = bounds.object(raw)
    if not obj then return nil, "request must be an object" end
    if obj.workspace_id ~= nil then return nil, "unknown field workspace_id" end
    local copy: Object = {}
    for k, v in pairs(obj) do copy[k] = v end
    if copy.overlay_id ~= nil then
        copy.workspace_id = copy.overlay_id
        copy.overlay_id = nil
    elseif copy.operation == "list" then
        copy.workspace_id = ""
        copy.owned = true
    end
    return M.decode(copy)
end

function M.decode_delivery(raw: unknown): (Object?, string?)
    local v = bounds.object(raw)
    if not v then return nil, "delivery request must be an object" end
    local extra = bounds.fields(v, {"operation", "workspace_id", "source_overlay_id", "version", "snapshot_digest", "source_node", "intent_id"})
    if extra then return nil, extra end
    local op = v.operation
    if op ~= "request" and op ~= "status" and op ~= "publish" and op ~= "preflight" then return nil, "unknown delivery operation" end
    local ws, src, ver = bounds.id(v.workspace_id), bounds.id(v.source_overlay_id), bounds.id(v.version)
    if not ws or not src or not ver then return nil, "delivery needs operation, workspace_id, source_overlay_id and version" end
    if (op == "request" or op == "preflight") and not bounds.digest_hex(v.snapshot_digest) then
        return nil, tostring(op) .. " needs the frozen snapshot_digest"
    end
    if v.snapshot_digest ~= nil and op ~= "request" and op ~= "preflight" then
        return nil, "snapshot_digest is only valid on request and preflight"
    end
    if (v.source_node ~= nil or v.intent_id ~= nil) and op ~= "status" then
        return nil, "source_node and intent_id are only valid on status"
    end
    return {operation = op, workspace_id = ws, source_workspace = src, version = ver,
        snapshot_digest = v.snapshot_digest, source_node = v.source_node, intent_id = v.intent_id}, nil
end

-- Public overlay MCP facade.
function M.overlay_call(raw: unknown): transaction.Result
    local req, err = M.decode_overlay(raw)
    if not req then return transaction.failure("INVALID", err or "invalid overlay request") end
    if req.operation == "guide" then return transaction.success(guide.read(req.section, req.include_example), false) end
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta()) or nil
    local workspace = meta and bounds.id(meta.workspace_id) or nil
    if not actor or not workspace then return transaction.failure("DENIED", "overlay requires an authenticated workspace caller") end
    local action = req.operation == "source" and "bee.gov.overlay.source"
        or ((req.operation == "list" or req.operation == "read") and "bee.gov.overlay.read" or "bee.gov.overlay.write")
    local resource = (req.operation == "list" and req.owned) and "own-overlays" or (req.operation == "source" and workspace or req.workspace_id)
    if not security.can(action, resource) then return transaction.failure("DENIED", "overlay operation is not authorized") end
    return M.execute(workspace, actor:id(), req)
end

return M
