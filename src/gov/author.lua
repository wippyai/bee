-- SPDX-License-Identifier: MIT
-- Workspace-owned overlay authoring, deterministic snapshots, bounded workspace
-- source reading, MCP overlay/delivery schemas, and author.freeze/load_snapshot.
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
M.MAX_TOTAL_BYTES = 16777216
M.MAX_READ_LIMIT = 16384
M.MAX_FILES = 256
M.MAX_PATH_BYTES = 240

local SNAPSHOT_SCHEMA = "bee.governance-workspace@1"
local FOLDER_READ_REF = "bee.gov:workspace_folder_read_ref"
local DEFAULT_FOLDER_READ = "bee.node.binding:read"
local BOUND_READ_POLICY = "bee.gov:workspace_folder_bound_read_policy"
local CATALOG_READ_POLICY = "bee.node.security:workspace_folder_read_policy"
local PRIVATE_ROOT = ".wippy"

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Operation = "create" | "put" | "append" | "remove" | "list" | "read" | "freeze" | "guide" | "source"
type Request = {
    operation: Operation, workspace_id: string, expected_revision: integer?,
    idempotency_key: string?, path: string?, content: string?, snapshot_digest: string?,
    offset: integer?, limit: integer?, result_digest: string?, owned: boolean?,
    section: string?, include_example: boolean?,
}
type StagedFile = {path: string, content: string, content_base64: string, digest: string, bytes: integer}
type Snapshot = {
    digest: string, files_digest: string, file_count: integer, total_bytes: integer,
    revision: integer, files: {StagedFile},
}

local MISSING_ARTIFACT_REMEDY = "freeze an overlay that holds entries.json, a JSON list of complete "
    .. "registry entries; read the overlay tool's guide operation for this destination's contract "
    .. "and one minimal example"
local INVALID_ARTIFACT_REMEDY = "write entries.json as a JSON list of complete registry entries, each "
    .. "with id, kind and a data object; read the overlay tool's guide operation for the exact shape "
    .. "and one minimal example"

local function refuse(code: string, message: string, target: string?, remedy: string?): Refusal
    return {code = code, target = target, message = message, remedy = remedy or "check overlay revision and file contents"}
end

local function now_ms(): integer
    return math.floor(time.now():unix_nano() / 1000000)
end

local function valid_path(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > M.MAX_PATH_BYTES or value:find("%c")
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
            operation = {type = "string", enum = {"guide", "source", "create", "list", "read", "put", "append", "remove", "freeze"},
                description = "guide reads this destination's authoring contract; list without overlay_id "
                    .. "returns your own overlay IDs, list with one returns its files"},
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
            section = {type = "string", pattern = "^[a-z0-9_-]+$", maxLength = 64,
                description = "guide section id from the guide index; without it guide returns the index"},
            include_example = {type = "boolean",
                description = "guide only: include the worked example with its entries JSON inline"},
        },
        examples = {
            {operation = "guide"},
            {operation = "list"},
            {operation = "read", overlay_id = "counter", path = "entries.json", offset = 0, limit = 16384},
            {operation = "put", overlay_id = "counter", expected_revision = 0,
                idempotency_key = "counter-1", path = "entries.json", content = "[]"},
        },
    }
end

function M.delivery_schema(): Object
    local identity = {type = "string", minLength = 1, maxLength = 160}
    local digest = {type = "string", pattern = "^[0-9a-f]{64}$",
        description = "lowercase SHA-256 of the frozen overlay snapshot"}
    return {
        type = "object", additionalProperties = false, required = {"operation", "source_overlay_id", "version"},
        properties = {
            operation = {type = "string", enum = {"request", "status", "preflight"},
                description = "request stages the version and reads its preflight verdict; "
                    .. "preflight checks destination admission for the frozen digest without staging; status reads a staged version"},
            workspace_id = {type = "string", minLength = 1, maxLength = 160,
                description = "This session's own workspace, the default; any other is refused"},
            source_overlay_id = identity,
            version = identity,
            snapshot_digest = digest,
            source_node = identity,
            intent_id = identity,
        },
        examples = {
            {operation = "preflight", source_overlay_id = "counter", version = "1.0.0",
                snapshot_digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},
            {operation = "request", source_overlay_id = "counter", version = "1.0.0",
                snapshot_digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},
            {operation = "status", source_overlay_id = "counter", version = "1.0.0"},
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
            return nil, "source needs a canonical path and a bounded file window"
        end
        return {operation = "source", workspace_id = "", path = sel, offset = offset, limit = limit}, nil
    end
    if op == "guide" then
        local extra = bounds.fields(value, {"operation", "workspace_id", "section", "include_example"})
        if extra then return nil, extra end
        if value.workspace_id ~= nil and value.workspace_id ~= "" then return nil, "guide names no overlay_id" end
        local req: Request = {operation = "guide", workspace_id = ""}
        if value.section ~= nil then
            local s = bounds.line(value.section, 64)
            if not s or not s:match("^[a-z0-9_%-]+$") then
                return nil, "section must be a guide section id from the guide index"
            end
            req.section = s
        end
        if value.include_example ~= nil then
            if type(value.include_example) ~= "boolean" then return nil, "include_example must be a boolean" end
            req.include_example = value.include_example
        end
        return req, nil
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
        if not d then return nil, "snapshot_digest must be a lowercase SHA-256 measurement" end
        req.snapshot_digest = d
    end
    if op == "read" then
        local offset = value.offset == nil and 0 or bounds.count(value.offset)
        local limit = value.limit == nil and M.MAX_READ_LIMIT or bounds.count(value.limit)
        if not offset or offset > M.MAX_FILE_BYTES or not limit or limit < 1 or limit > M.MAX_READ_LIMIT then
            return nil, "read offset or limit is outside the bounded file window"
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
            if not rd then return nil, "result_digest must be a lowercase SHA-256 measurement" end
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
                return nil, "content exceeds 4 MiB or is empty"
            end
            req.content = value.content :: string
        else
            local enc = value.content_base64
            if type(enc) ~= "string" or #(enc :: string) > 5592408 then return nil, "content_base64 exceeds file bound" end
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
    local rel = bounds.subpath(path, M.MAX_PATH_BYTES)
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

-- Deterministic overlay snapshot measurement (binds overlay, revision, and files).
local function measure_snapshot(overlay: string, revision: integer, raw_files: {StagedFile}): (Snapshot?, string?)
    if not bounds.id(overlay) or revision < 0 or revision > 9007199254740991 then
        return nil, "invalid overlay identity or revision"
    end
    if #raw_files > M.MAX_FILES then return nil, "overlay exceeds file count limit" end
    local files: {StagedFile} = {}
    local paths: {[string]: boolean} = {}
    local total = 0
    for i, item in ipairs(raw_files) do
        local p = valid_path(item.path)
        if not p then return nil, "overlay has a noncanonical relative path" end
        if #item.content > M.MAX_FILE_BYTES then return nil, "overlay file exceeds byte limit" end
        total = total + #item.content
        if total > M.MAX_TOTAL_BYTES then return nil, "overlay exceeds total byte limit" end
        if paths[p] then return nil, "overlay has duplicate file paths" end
        paths[p] = true
        local dig, derr = hash.sha256(item.content)
        if not dig then return nil, tostring(derr or "measure overlay file") end
        local enc = item.content_base64 ~= "" and item.content_base64 or assert(base64.encode(item.content))
        files[i] = {path = p, content = item.content, content_base64 = enc, digest = dig, bytes = #item.content}
    end
    table.sort(files, function(a: StagedFile, b: StagedFile): boolean return a.path < b.path end)
    for _, f in ipairs(files) do
        local off = 1
        while true do
            local sep = f.path:find("/", off, true)
            if not sep then break end
            if paths[f.path:sub(1, sep - 1)] then return nil, "overlay has a file-directory path collision" end
            off = sep + 1
        end
    end
    local framed: {string} = {}
    for i, f in ipairs(files) do
        local rec, rerr = canonical.encode({path = f.path, bytes = f.bytes, digest = f.digest})
        if not rec then return nil, rerr or "cannot encode file measurement" end
        framed[i] = tostring(#rec) .. ":" .. rec
    end
    local files_digest, fderr = hash.sha256(table.concat(framed))
    if not files_digest then return nil, tostring(fderr) end
    local encoded, eerr = canonical.encode({
        schema_revision = SNAPSHOT_SCHEMA, workspace_id = overlay, revision = revision,
        files_digest = files_digest, file_count = #files, total_bytes = total,
    })
    if not encoded then return nil, eerr or "cannot encode overlay snapshot" end
    local dig, derr = hash.sha256(encoded)
    if not dig then return nil, tostring(derr) end
    return {
        digest = dig, files_digest = files_digest, file_count = #files, total_bytes = total,
        revision = revision, files = files,
    }, nil
end

local function encode_snapshot(overlay: string, snap: Snapshot): string
    local rows: {Object} = {}
    for i, f in ipairs(snap.files) do
        rows[i] = {path = f.path, content_base64 = f.content_base64, digest = f.digest, bytes = f.bytes}
    end
    return assert(json.encode({
        schema_revision = SNAPSHOT_SCHEMA, overlay_id = overlay, revision = snap.revision,
        files_digest = snap.files_digest, file_count = snap.file_count, total_bytes = snap.total_bytes,
        files = rows,
    }))
end

local function decode_snapshot(raw_bytes: string, overlay: string, expected_digest: string): (Snapshot?, string?)
    if raw_bytes == "" then return nil, "overlay snapshot payload is empty" end
    local ok, decoded = pcall(json.decode, raw_bytes)
    local env = ok and bounds.object(decoded) or nil
    if not env or env.schema_revision ~= SNAPSHOT_SCHEMA or env.overlay_id ~= overlay then
        return nil, "overlay snapshot is corrupt"
    end
    local rev = bounds.count(env.revision)
    local raw_files = bounds.array(env.files, M.MAX_FILES)
    if not rev or rev < 1 or not raw_files then return nil, "overlay snapshot is corrupt" end
    local files: {StagedFile} = {}
    for i, item in ipairs(raw_files) do
        local row = bounds.object(item)
        local p = row and valid_path(row.path) or nil
        local enc = row and type(row.content_base64) == "string" and (row.content_base64 :: string) or nil
        local dig = row and bounds.digest_hex(row.digest) or nil
        local sz = row and bounds.count(row.bytes) or nil
        if not p or not enc or not dig or not sz or sz > M.MAX_FILE_BYTES then
            return nil, "overlay snapshot file is corrupt"
        end
        local content, derr = base64.decode(enc)
        if not content or derr or #content ~= sz or base64.encode(content) ~= enc then
            return nil, "overlay snapshot file content is corrupt"
        end
        if hash.sha256(content) ~= dig then return nil, "overlay snapshot file digest is corrupt" end
        files[i] = {path = p, content = content, content_base64 = enc, digest = dig, bytes = sz}
    end
    local snap, merr = measure_snapshot(overlay, rev, files)
    if not snap or snap.digest ~= expected_digest or snap.files_digest ~= env.files_digest
        or snap.file_count ~= env.file_count or snap.total_bytes ~= env.total_bytes then
        return nil, merr or "overlay snapshot digest mismatch"
    end
    return snap, nil
end

local function load_staged_files(tx: sql.Transaction, workspace: string, owner_id: string, overlay: string): ({StagedFile}?, string?)
    local rows, ferr = tx:query(
        "SELECT path, content_base64, digest, size_bytes FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? ORDER BY path ASC",
        {workspace, owner_id, overlay})
    if ferr then return nil, tostring(ferr) end
    local files: {StagedFile} = {}
    for i, r in ipairs(rows or {}) do
        local p = valid_path(r.path)
        local enc = type(r.content_base64) == "string" and (r.content_base64 :: string) or nil
        local dig = bounds.digest_hex(r.digest)
        local sz = bounds.count(r.size_bytes)
        if not p or not enc or not dig or not sz or sz > M.MAX_FILE_BYTES then
            return nil, "overlay file row is corrupt"
        end
        local content, derr = base64.decode(enc)
        if not content or derr or #content ~= sz or hash.sha256(content) ~= dig then
            return nil, "overlay file content is corrupt"
        end
        files[i] = {path = p, content = content, content_base64 = enc, digest = dig, bytes = sz}
    end
    return files, nil
end

local function files_map(files: {StagedFile}): {[string]: string}
    local map: {[string]: string} = {}
    for _, f in ipairs(files) do map[f.path] = f.content end
    return map
end

local function request_fingerprint(req: Request): string
    local content_dig: string? = nil
    if req.operation == "put" or req.operation == "append" then
        content_dig = assert(hash.sha256(req.content or ""))
    end
    local body: Object = {
        operation = req.operation,
        expected_revision = req.expected_revision,
        path = req.path,
        offset = req.offset,
        result_digest = req.result_digest,
        content_sha256 = content_dig,
    }
    return req.operation .. ":" .. assert(hash.sha256(assert(canonical.encode(body))))
end

-- Build Artifact from staged overlay files (entries.json + optional Lua files).
local function build_artifact_from_files(files: {[string]: string}, overlay: string, node: string, version: string, maker: string): (artifact.Artifact?, Refusal?)
    local entries_raw = files["entries.json"]
    if not entries_raw then return nil, refuse("MISSING_ARTIFACT", "the frozen overlay holds no entries.json", overlay, MISSING_ARTIFACT_REMEDY) end
    local ok, decoded = pcall(json.decode, entries_raw)
    local list = ok and bounds.dense_list(decoded, artifact.MAX_ENTRIES, "entries.json") or nil
    if not list then
        return nil, refuse("INVALID_ARTIFACT", "entries.json must be a JSON array of registry entries", overlay, INVALID_ARTIFACT_REMEDY)
    end
    local entries: {artifact.Entry} = {}
    for idx, raw in ipairs(list) do
        local item = bounds.object(raw)
        if not item then
            return nil, refuse("INVALID_ARTIFACT", "entries.json[" .. tostring(idx) .. "] must be an object", overlay, INVALID_ARTIFACT_REMEDY)
        end
        local raw_data = bounds.object(item.data)
        if not raw_data then
            return nil, refuse("INVALID_ARTIFACT", "entries.json[" .. tostring(idx) .. "] requires a data object", tostring(item.id or overlay), INVALID_ARTIFACT_REMEDY)
        end
        local data: Object = {}
        for k, v in pairs(raw_data) do data[k] = v end
        if type(data.source) == "string" and (data.source :: string):sub(1, 7) == "file://" then
            local rel = valid_path((data.source :: string):sub(8))
            local src = rel and files[rel] or nil
            if not src then
                return nil, refuse("INVALID_ARTIFACT", "entries.json references missing file " .. (data.source :: string):sub(8), tostring(item.id), INVALID_ARTIFACT_REMEDY)
            end
            data.source = src
        end
        local entry: Object = {id = tostring(item.id or ""), kind = tostring(item.kind or ""), data = data}
        if item.meta ~= nil then entry.meta = item.meta end
        entries[idx] = entry :: artifact.Entry
    end
    local comp = overlay:sub(1, 7) == "driver." and ("bee." .. overlay) or ("app." .. overlay)
    local art, aerr = artifact.create(entries, {node = node, component = comp, version = version, maker = maker})
    if not art then
        return nil, refuse("INVALID_ARTIFACT", aerr and aerr.message or "entries.json is invalid", overlay, INVALID_ARTIFACT_REMEDY)
    end
    return art, nil
end

local function actor_workspace(): (string?, boolean)
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta()) or nil
    if meta and meta.workspace_id ~= nil then
        local ws = bounds.id(meta.workspace_id)
        if not ws then return nil, true end
        return ws, false
    end
    return nil, false
end

local function valid_workspace_id(value: unknown): string?
    if type(value) ~= "string" or #value ~= 32 or value:find("[^0-9a-f]") then return nil end
    return value
end

local function valid_subpath(value: unknown): string?
    if value == "" then return "" end
    if type(value) ~= "string" or #value > 512 or value:find("%c") or value:find("\\", 1, true) then
        return nil
    end
    local normalized = bounds.subpath(value, 512)
    if not normalized or normalized ~= value then return nil end
    for seg in normalized:gmatch("[^/]+") do
        if seg == PRIVATE_ROOT or seg == "." or seg == ".." then return nil end
    end
    return normalized
end

local function valid_root_directory(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > 512 or value:find("%c")
        or value:find("${", 1, true) or value:find("\\", 1, true) then
        return nil
    end
    for seg in value:gmatch("[^/]+") do
        if seg == ".." or seg == PRIVATE_ROOT then return nil end
    end
    return value
end

local function folder_read_target(): string?
    local ref = registry.get(FOLDER_READ_REF)
    if not ref then return DEFAULT_FOLDER_READ end
    local obj = bounds.object(ref)
    if not obj then return nil end
    local data = obj.data ~= nil and bounds.object(obj.data) or nil
    if obj.data ~= nil and not data then return nil end
    local direct = obj.resource_ref ~= nil and bounds.id(obj.resource_ref) or nil
    local nested = data and data.resource_ref ~= nil and bounds.id(data.resource_ref) or nil
    if obj.resource_ref ~= nil and not direct then return nil end
    if data and data.resource_ref ~= nil and not nested then return nil end
    if direct and nested and direct ~= nested then return nil end
    return direct or nested
end

local function has_workspace_grant(workspace_id: string): boolean
    return security.can("bee.node.workspace.read", workspace_id)
        or security.can("bee.gov.delivery.read", workspace_id)
        or security.can("bee.gov.delivery.manage", workspace_id)
        or security.can("bee.gov.delivery.activate", workspace_id)
        or security.can("bee.gov.overlay.source", workspace_id)
end

-- Resolve a workspace's admitted folder from the node catalog while preserving
-- the verified current principal. Never mints an actor or allows cross-workspace reads.
function M.resolve_workspace_folder(workspace_id: string): (Object?, string?, string?)
    local ws = valid_workspace_id(workspace_id)
    if not ws then return nil, "INVALID", "workspace_id must be 32 lowercase hex digits" end
    local actor = security.actor()
    if not actor then return nil, "DENIED", "workspace folder access requires an authenticated principal" end
    local actor_ws, bad_ws = actor_workspace()
    if bad_ws then return nil, "DENIED", "authenticated workspace identity is invalid" end
    if actor_ws ~= nil then
        if valid_workspace_id(actor_ws) ~= ws then
            return nil, "DENIED", "workspace folder belongs to another workspace"
        end
        if not has_workspace_grant(ws) then
            return nil, "DENIED", "caller is not authorized to read this workspace folder"
        end
    else
        local actor_id = actor:id()
        if not has_workspace_grant(ws) and actor_id ~= "bee.gov.activation" and actor_id ~= "bee.gov.recovery" then
            return nil, "DENIED", "caller is not authorized to read this workspace folder"
        end
    end
    local target = folder_read_target()
    if not target then return nil, "UNAVAILABLE", "workspace folder read reference is invalid" end
    local raw: unknown, cerr: unknown
    if target == DEFAULT_FOLDER_READ and not security.can("bee.node.workspace.read", ws) then
        local policy_id = actor_ws ~= nil and BOUND_READ_POLICY or CATALOG_READ_POLICY
        local policy = security.policy(policy_id)
        if not policy then return nil, "UNAVAILABLE", "workspace folder read policy unavailable" end
        local scope = security.new_scope({policy})
        local executor, exec_err = funcs.new():with_scope(scope)
        if not executor then return nil, "UNAVAILABLE", tostring(exec_err or "workspace folder read executor unavailable") end
        raw, cerr = executor:call(target, {workspace_id = ws})
    else
        raw, cerr = funcs.call(target, {workspace_id = ws})
    end
    if cerr then return nil, "UNAVAILABLE", tostring(cerr) end
    local rep = bounds.object(raw)
    if not rep or rep.ok ~= true then
        return nil, "DENIED", "workspace is unknown or unavailable"
    end
    local val = bounds.object(rep.value)
    local row = val and bounds.object(val.workspace) or nil
    local returned_ws = row and valid_workspace_id(row.workspace_id) or nil
    local root_ref = row and bounds.id(row.root_ref) or nil
    local subpath = row and valid_subpath(row.subpath) or nil
    if not returned_ws or returned_ws ~= ws or not root_ref or #root_ref > 160
        or not root_ref:match("^[a-z][a-z0-9_.]*:[A-Za-z0-9_.-]+$") or subpath == nil then
        return nil, "UNAVAILABLE", "workspace catalog returned an invalid folder"
    end
    local root = registry.get(root_ref)
    local root_data = root and bounds.object(root.data) or nil
    local directory = root_data and valid_root_directory(root_data.directory) or nil
    local base = root_data and root_data.base or nil
    if not root or root.kind ~= "fs.directory" or not directory or (base ~= nil and base ~= "project") then
        return nil, "UNAVAILABLE", "workspace folder root is invalid"
    end
    return {root_ref = root_ref, directory = directory, base = base, subpath = subpath}, nil, nil
end

function M.workspace_folder(workspace_id: string): Object?
    local folder = M.resolve_workspace_folder(workspace_id)
    return folder
end

-- Public contract: author.freeze(workspace, overlay, revision) -> Artifact | Refusal.
function M.freeze(workspace: string, overlay: string, revision: integer, opts: {owner_id: string?, node: string?, version: string?}?): (artifact.Artifact?, Refusal?)
    local cfg = opts or {}
    local actor = security.actor()
    local actor_ws, bad_ws = actor_workspace()
    if bad_ws then return nil, refuse("DENIED", "authenticated workspace identity is invalid", overlay) end
    if actor_ws and not cfg.owner_id and actor_ws ~= workspace then
        return nil, refuse("DENIED", "overlay belongs to another workspace", overlay)
    end
    local owner_id = cfg.owner_id or (actor_ws and ("workspace:" .. actor_ws)) or (actor and actor:id()) or "local"
    local node = cfg.node or system.node.id() or "local"
    local db, err = store.open()
    if not db then return nil, err end
    local snap_res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local ov_rows, qerr = tx:query(
            "SELECT revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ?",
            {workspace, owner_id, overlay})
        if qerr then return transaction.sql_failure(qerr, "read overlay") end
        if not ov_rows or #ov_rows == 0 then return transaction.failure("NOT_FOUND", "overlay does not exist") end
        local cur_rev = math.floor(tonumber(ov_rows[1].revision) or 0)
        if cur_rev ~= revision then return transaction.failure("CONFLICT", "overlay revision mismatch") end
        local files, ferr = load_staged_files(tx, workspace, owner_id, overlay)
        if not files then return transaction.failure("INTERNAL", ferr or "read overlay files") end
        local snap, serr = measure_snapshot(overlay, cur_rev, files)
        if not snap then return transaction.failure("INVALID", serr or "overlay cannot be frozen") end
        local payload = encode_snapshot(overlay, snap)
        local _, ierr = tx:execute(
            "INSERT OR IGNORE INTO gov_staging_snapshots(workspace_id, owner_id, overlay_id, revision, digest, artifact_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
            {workspace, owner_id, overlay, cur_rev, snap.digest, payload, now_ms()})
        if ierr then return transaction.sql_failure(ierr, "save overlay snapshot") end
        return transaction.success(snap, false)
    end))
    if not snap_res.ok then
        return nil, refuse(snap_res.code or "UNAVAILABLE", snap_res.message or "freeze failed", overlay)
    end
    local snap = snap_res.value :: Snapshot
    return build_artifact_from_files(files_map(snap.files), overlay, node, cfg.version or ("0.0." .. tostring(snap.revision)), owner_id)
end

function M.load_snapshot(workspace: string, owner_id: string, overlay: string, digest: string, node: string, version: string): (artifact.Artifact?, Refusal?)
    local actor_ws, bad_ws = actor_workspace()
    if bad_ws then return nil, refuse("DENIED", "authenticated workspace identity is invalid", overlay) end
    if actor_ws and actor_ws ~= workspace then
        return nil, refuse("DENIED", "snapshot belongs to another workspace", overlay)
    end
    local db, err = store.open()
    if not db then return nil, err end
    local lookup_ws: string = workspace
    local lookup_owner: string = actor_ws and ("workspace:" .. actor_ws) or owner_id
    local rows, qerr = db:query(
        "SELECT artifact_bytes FROM gov_staging_snapshots WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND digest = ?",
        {lookup_ws, lookup_owner, overlay, digest})
    if not qerr and (not rows or #rows == 0) and actor_ws and owner_id ~= lookup_owner then
        rows, qerr = db:query(
            "SELECT artifact_bytes FROM gov_staging_snapshots WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND digest = ?",
            {workspace, owner_id, overlay, digest})
    elseif not qerr and (not rows or #rows == 0) and not actor_ws and workspace ~= "" then
        rows, qerr = db:query(
            "SELECT artifact_bytes FROM gov_staging_snapshots WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND digest = ?",
            {"", owner_id, overlay, digest})
    end
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if not rows or #rows == 0 then
        return nil, refuse("MISSING_ARTIFACT", "the frozen overlay holds no entries.json", overlay, MISSING_ARTIFACT_REMEDY)
    end
    local bytes = tostring(rows[1].artifact_bytes)
    if bytes == "" then
        return nil, refuse("MISSING_ARTIFACT", "the frozen overlay holds no entries.json", overlay, MISSING_ARTIFACT_REMEDY)
    end
    local snap, serr = decode_snapshot(bytes, overlay, digest)
    if not snap then return nil, refuse("DIGEST_MISMATCH", serr or "overlay snapshot is corrupt", digest) end
    return build_artifact_from_files(files_map(snap.files), overlay, node, version, owner_id)
end

-- Execute a decoded overlay authoring request against gov_staging_* tables.
function M.execute(workspace: string, owner_id: string, req: Request): transaction.Result
    if req.operation == "guide" then
        return transaction.success(guide.read(req.section, req.include_example), false)
    end
    if req.operation == "source" then
        if not bounds.id(workspace) then
            return transaction.failure("DENIED", "source requires an authenticated workspace")
        end
        local folder, code, message = M.resolve_workspace_folder(workspace)
        if not folder then
            return transaction.failure(code or "DENIED", message or "workspace is unknown or unavailable")
        end
        return M.source_read(folder, req)
    end
    local db, derr = store.open()
    if not db then return transaction.failure("UNAVAILABLE", derr and derr.message or "database unavailable") end
    local overlay = req.workspace_id

    if req.operation == "list" or req.operation == "read" then
        return transaction.release(db, "gov", transaction.read(db, "gov", function(tx: sql.Transaction): transaction.Result
            if req.operation == "list" and req.owned then
                local rows, qerr = tx:query(
                    "SELECT overlay_id, revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? ORDER BY overlay_id ASC",
                    {workspace, owner_id})
                if qerr then return transaction.sql_failure(qerr, "list owned overlays") end
                local list: {Object} = {}
                for _, r in ipairs(rows or {}) do
                    list[#list + 1] = {overlay_id = tostring(r.overlay_id), revision = math.floor(tonumber(r.revision) or 0)}
                end
                return transaction.success({overlays = list}, false)
            end
            local ov_rows, oerr = tx:query(
                "SELECT revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ?",
                {workspace, owner_id, overlay})
            if oerr then return transaction.sql_failure(oerr, "read overlay") end
            if not ov_rows or #ov_rows == 0 then return transaction.failure("NOT_FOUND", "overlay does not exist") end
            local cur_rev = math.floor(tonumber(ov_rows[1].revision) or 0)

            local snap: Snapshot? = nil
            if req.snapshot_digest then
                local srows, serr = tx:query(
                    "SELECT artifact_bytes FROM gov_staging_snapshots WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND digest = ?",
                    {workspace, owner_id, overlay, req.snapshot_digest})
                if serr then return transaction.sql_failure(serr, "read overlay snapshot") end
                if not srows or #srows == 0 then return transaction.failure("NOT_FOUND", "overlay snapshot does not exist") end
                local decoded, derr2 = decode_snapshot(tostring(srows[1].artifact_bytes), overlay, req.snapshot_digest)
                if not decoded then return transaction.failure("INTERNAL", derr2 or "overlay snapshot is corrupt") end
                snap = decoded
            end

            if req.operation == "list" then
                local out_files: {Object} = {}
                local rev = cur_rev
                if snap then
                    rev = snap.revision
                    for i, f in ipairs(snap.files) do
                        out_files[i] = {path = f.path, digest = f.digest, size_bytes = f.bytes, bytes = f.bytes}
                    end
                    return transaction.success({
                        overlay_id = overlay, revision = rev, files = out_files,
                        digest = snap.digest, snapshot_digest = snap.digest,
                        files_digest = snap.files_digest, file_count = snap.file_count, total_bytes = snap.total_bytes,
                    }, false)
                end
                local rows, ferr = tx:query(
                    "SELECT path, digest, size_bytes FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? ORDER BY path ASC",
                    {workspace, owner_id, overlay})
                if ferr then return transaction.sql_failure(ferr, "list overlay files") end
                for i, r in ipairs(rows or {}) do
                    local sz = math.floor(tonumber(r.size_bytes) or 0)
                    out_files[i] = {path = tostring(r.path), digest = tostring(r.digest), size_bytes = sz, bytes = sz}
                end
                return transaction.success({overlay_id = overlay, revision = rev, files = out_files}, false)
            end

            -- read
            local off, lim = req.offset or 0, req.limit or M.MAX_READ_LIMIT
            local raw_bytes: string? = nil
            local file_digest = ""
            local rev = cur_rev
            if snap then
                rev = snap.revision
                for _, f in ipairs(snap.files) do
                    if f.path == req.path then raw_bytes, file_digest = f.content, f.digest; break end
                end
                if not raw_bytes then return transaction.failure("NOT_FOUND", "overlay snapshot file does not exist") end
            else
                local rows, ferr = tx:query(
                    "SELECT content_base64, digest, size_bytes FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND path = ?",
                    {workspace, owner_id, overlay, req.path})
                if ferr then return transaction.sql_failure(ferr, "read overlay file") end
                if not rows or #rows == 0 then return transaction.failure("NOT_FOUND", "overlay file does not exist") end
                raw_bytes = assert(base64.decode(tostring(rows[1].content_base64)))
                file_digest = tostring(rows[1].digest)
            end
            local bytes = raw_bytes :: string
            if off > #bytes then return transaction.failure("INVALID", "read window is outside the file") end
            local chunk = bytes:sub(off + 1, off + lim)
            local reply: Object = {
                overlay_id = overlay, revision = rev, path = req.path, offset = off,
                content_base64 = assert(base64.encode(chunk)), digest = file_digest,
                bytes = #bytes, size_bytes = #bytes, chunk_bytes = #chunk,
                next_offset = off + #chunk, eof = (off + #chunk) >= #bytes,
            }
            if snap then
                reply.snapshot_digest, reply.files_digest = snap.digest, snap.files_digest
                reply.file_count, reply.total_bytes = snap.file_count, snap.total_bytes
            end
            return transaction.success(reply, false)
        end))
    end

    -- Write operations: create, put, append, remove, freeze (all atomic in one transaction).
    local fp = request_fingerprint(req)
    return transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local ov_rows, oerr = tx:query(
            "SELECT revision FROM gov_staging_overlays WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ?",
            {workspace, owner_id, overlay})
        if oerr then return transaction.sql_failure(oerr, "read overlay") end
        local exists = ov_rows ~= nil and #ov_rows > 0
        local cur_rev = exists and math.floor(tonumber(ov_rows[1].revision) or 0) or 0

        if req.idempotency_key then
            local idem, ierr = tx:query(
                "SELECT operation, result_json FROM gov_staging_idempotency WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND key = ?",
                {workspace, owner_id, overlay, req.idempotency_key})
            if ierr then return transaction.sql_failure(ierr, "read overlay receipt") end
            if idem and #idem > 0 then
                if tostring(idem[1].operation) ~= fp then
                    return transaction.failure("CONFLICT", "idempotency_key was used by a different overlay request")
                end
                return transaction.success(json.decode(tostring(idem[1].result_json)), true)
            end
        end

        if req.operation == "create" then
            if exists then return transaction.failure("CONFLICT", "overlay already exists") end
            local _, ins_err = tx:execute(
                "INSERT INTO gov_staging_overlays(workspace_id, owner_id, overlay_id, revision, updated_at) VALUES (?, ?, ?, 1, ?)",
                {workspace, owner_id, overlay, now_ms()})
            if ins_err then return transaction.sql_failure(ins_err, "create overlay") end
            local val: Object = {overlay_id = overlay, revision = 1}
            local _, rec_err = tx:execute(
                "INSERT INTO gov_staging_idempotency(workspace_id, owner_id, overlay_id, key, operation, result_json) VALUES (?, ?, ?, ?, ?, ?)",
                {workspace, owner_id, overlay, req.idempotency_key, fp, assert(json.encode(val))})
            if rec_err then return transaction.sql_failure(rec_err, "record overlay receipt") end
            return transaction.success(val, false)
        end

        if not exists then return transaction.failure("NOT_FOUND", "overlay does not exist") end
        if req.expected_revision ~= cur_rev then
            return transaction.failure("CONFLICT", "expected_revision " .. tostring(req.expected_revision) .. " does not match " .. tostring(cur_rev))
        end

        if req.operation == "freeze" then
            local files, ferr = load_staged_files(tx, workspace, owner_id, overlay)
            if not files then return transaction.failure("INTERNAL", ferr or "read overlay files") end
            local snap, serr = measure_snapshot(overlay, cur_rev, files)
            if not snap then return transaction.failure("INVALID", serr or "overlay cannot be frozen") end
            local existing, ex_err = tx:query(
                "SELECT artifact_bytes FROM gov_staging_snapshots WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND digest = ?",
                {workspace, owner_id, overlay, snap.digest})
            if ex_err then return transaction.sql_failure(ex_err, "read overlay snapshot") end
            if existing and #existing > 0 then
                local verified, verr = decode_snapshot(tostring(existing[1].artifact_bytes), overlay, snap.digest)
                if not verified then return transaction.failure("INTERNAL", verr or "overlay snapshot is corrupt") end
            else
                local _, ins_err = tx:execute(
                    "INSERT INTO gov_staging_snapshots(workspace_id, owner_id, overlay_id, revision, digest, artifact_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    {workspace, owner_id, overlay, cur_rev, snap.digest, encode_snapshot(overlay, snap), now_ms()})
                if ins_err then return transaction.sql_failure(ins_err, "save overlay snapshot") end
            end
            local val: Object = {
                overlay_id = overlay, revision = cur_rev, digest = snap.digest, snapshot_digest = snap.digest,
                files_digest = snap.files_digest, file_count = snap.file_count, total_bytes = snap.total_bytes,
            }
            local _, rec_err = tx:execute(
                "INSERT INTO gov_staging_idempotency(workspace_id, owner_id, overlay_id, key, operation, result_json) VALUES (?, ?, ?, ?, ?, ?)",
                {workspace, owner_id, overlay, req.idempotency_key, fp, assert(json.encode(val))})
            if rec_err then return transaction.sql_failure(rec_err, "record overlay receipt") end
            return transaction.success(val, false)
        end

        local next_rev = cur_rev + 1
        local val: Object = {overlay_id = overlay, revision = next_rev, path = req.path}
        if req.operation == "remove" then
            local rem, rerr = tx:execute(
                "DELETE FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND path = ?",
                {workspace, owner_id, overlay, req.path})
            if rerr then return transaction.sql_failure(rerr, "remove overlay file") end
            if not rem or rem.rows_affected ~= 1 then
                return transaction.failure("NOT_FOUND", "overlay file does not exist")
            end
        else
            local content = req.content or ""
            if req.operation == "append" then
                local cur_rows, qerr = tx:query(
                    "SELECT content_base64 FROM gov_staging_files WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND path = ?",
                    {workspace, owner_id, overlay, req.path})
                if qerr then return transaction.sql_failure(qerr, "read overlay file") end
                if not cur_rows or #cur_rows == 0 then
                    return transaction.failure("NOT_FOUND", "overlay file does not exist; put the first chunk")
                end
                local prev = assert(base64.decode(tostring(cur_rows[1].content_base64)))
                if #prev ~= req.offset then
                    return transaction.failure("CONFLICT", "append offset does not match file length")
                end
                content = prev .. content
                if #content > M.MAX_FILE_BYTES then
                    return transaction.failure("INVALID", "append exceeds the 4 MiB file bound or is empty")
                end
            end
            local dig = assert(hash.sha256(content))
            if req.result_digest and req.result_digest ~= dig then
                local msg = req.operation == "append" and "append result_digest does not match assembled file"
                    or "put result_digest does not match the written file"
                return transaction.failure("INVALID", msg)
            end
            local _, perr = tx:execute(
                "INSERT INTO gov_staging_files(workspace_id, owner_id, overlay_id, path, content_base64, digest, size_bytes) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(workspace_id, owner_id, overlay_id, path) DO UPDATE SET content_base64 = excluded.content_base64, digest = excluded.digest, size_bytes = excluded.size_bytes",
                {workspace, owner_id, overlay, req.path, assert(base64.encode(content)), dig, #content})
            if perr then return transaction.sql_failure(perr, "write overlay file") end
            val.digest, val.size_bytes = dig, #content
        end
        local staged, ferr = load_staged_files(tx, workspace, owner_id, overlay)
        if not staged then return transaction.failure("INTERNAL", ferr or "validate overlay files") end
        local _, verr = measure_snapshot(overlay, next_rev, staged)
        if verr then return transaction.failure("INVALID", verr) end
        local upd, uerr = tx:execute(
            "UPDATE gov_staging_overlays SET revision = ?, updated_at = ? WHERE workspace_id = ? AND owner_id = ? AND overlay_id = ? AND revision = ?",
            {next_rev, now_ms(), workspace, owner_id, overlay, cur_rev})
        if uerr then return transaction.sql_failure(uerr, "advance overlay revision") end
        if not upd or upd.rows_affected ~= 1 then return transaction.failure("CONFLICT", "overlay changed during mutation") end
        local _, rec_err = tx:execute(
            "INSERT INTO gov_staging_idempotency(workspace_id, owner_id, overlay_id, key, operation, result_json) VALUES (?, ?, ?, ?, ?, ?)",
            {workspace, owner_id, overlay, req.idempotency_key, fp, assert(json.encode(val))})
        if rec_err then return transaction.sql_failure(rec_err, "record overlay receipt") end
        return transaction.success(val, false)
    end))
end

function M.decode_overlay(raw: unknown): (Request?, string?)
    local obj = bounds.object(raw)
    if not obj then return nil, "request must be an object" end
    local extra = bounds.fields(obj, {"operation", "overlay_id", "expected_revision", "idempotency_key",
        "path", "content", "content_base64", "snapshot_digest", "offset", "limit", "result_digest",
        "section", "include_example"})
    if extra then return nil, extra end
    if (obj.operation == "guide" or obj.operation == "source") and obj.overlay_id ~= nil then
        return nil, tostring(obj.operation) .. " names no overlay_id"
    end
    local copy: Object = {}
    for k, v in pairs(obj) do copy[k] = v end
    copy.workspace_id = copy.overlay_id
    copy.overlay_id = nil
    if copy.operation == "list" and copy.workspace_id == nil then
        copy.workspace_id, copy.owned = "", true
    end
    local req, derr = M.decode(copy)
    if not req then
        return nil, derr and derr:gsub("workspace_id", "overlay_id"):gsub("workspace", "overlay") or nil
    end
    return req, nil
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
    if v.snapshot_digest ~= nil then
        if (op ~= "request" and op ~= "preflight") or not bounds.digest_hex(v.snapshot_digest) then
            return nil, "snapshot_digest is only valid on request and preflight and must be a lowercase SHA-256 measurement"
        end
    elseif op == "request" or op == "preflight" then
        return nil, tostring(op) .. " needs the frozen snapshot_digest"
    end
    local snode: string? = nil
    local intent: string? = nil
    if v.source_node ~= nil or v.intent_id ~= nil then
        if op ~= "status" then
            return nil, "source_node and intent_id are only valid on status; preflight stages nothing, request stages a version"
        end
        snode = bounds.id(v.source_node)
        intent = bounds.id(v.intent_id)
        if v.source_node ~= nil and not snode then return nil, "source_node is not an identifier" end
        if v.intent_id ~= nil and not intent then return nil, "intent_id is not an identifier" end
    end
    return {
        operation = op, workspace_id = ws, source_workspace = src, version = ver,
        snapshot_digest = v.snapshot_digest, source_node = snode, intent_id = intent,
    }, nil
end

-- Public overlay MCP facade. Overlays authored by a workspace's agents belong
-- to that authenticated workspace; unbound principals author as themselves.
function M.overlay_call(raw: unknown): transaction.Result
    local req, err = M.decode_overlay(raw)
    if not req then return transaction.failure("INVALID", err or "invalid overlay request") end
    if req.operation == "guide" then return transaction.success(guide.read(req.section, req.include_example), false) end
    local actor = security.actor()
    if not actor then return transaction.failure("DENIED", "overlay operation is not authorized") end
    local workspace, bad_ws = actor_workspace()
    if bad_ws then return transaction.failure("DENIED", "authenticated workspace identity is invalid") end
    if req.operation == "source" and not workspace then
        return transaction.failure("DENIED", "source requires an authenticated workspace")
    end
    local action = req.operation == "source" and "bee.gov.overlay.source"
        or ((req.operation == "list" or req.operation == "read") and "bee.gov.overlay.read" or "bee.gov.overlay.write")
    local resource = req.operation == "source" and workspace
        or (req.operation == "list" and req.owned) and "own-overlays"
        or req.workspace_id
    if not security.can(action, resource) then
        return transaction.failure("DENIED", "overlay operation is not authorized")
    end
    local storage_ws = workspace or ""
    local owner_id = workspace and ("workspace:" .. workspace) or actor:id()
    local res = M.execute(storage_ws, owner_id, req)
    if not res.ok and req.operation ~= "source" and type(res.message) == "string" then
        res.message = (res.message :: string):gsub("workspace_id", "overlay_id"):gsub("workspace", "overlay")
    end
    return res
end

return M
