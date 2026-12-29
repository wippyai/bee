-- MIT. Host executable measurements (content digest or probe output), recorded
-- with the file identity and reused while a fresh stat matches.
--
-- Identity is device, inode, size, change and modification time; writes, renames
-- and chmods change it. Windows reports only modification time and virtual
-- filesystems none, so such identities pin no digest. Fields are decimal text,
-- since nanoseconds exceed JSON number precision.
local sql = require("sql")
local json = require("json")
local time = require("time")
local bounds = require("bounds")
local node_database = require("node_database")
local types = require("types")
local M = {}
-- Filesystem stamps are coarse, so only a file whose last change precedes the
-- measurement by more than two seconds is recorded.
M.GRANULE_NS = 2000000000

type Identity = {dev: string?, ino: string?, size: integer, ctime_ns: string?, mtime_ns: string}
type Info = {size: number, dev: unknown, ino: unknown, ctime_ns: unknown, mtime_ns: unknown}

local function whole(value: unknown): integer?
    if type(value) ~= "number" then return nil end
    return math.tointeger(value)
end

local function decimal(value: unknown): string?
    if type(value) == "string" then return value:match("^%d+$") and value or nil end
    local number = whole(value)
    if number == nil or number < 0 then return nil end
    return string.format("%d", number)
end

-- The identity a stat reports, or nil without a modification time.
function M.observed(info: Info): Identity?
    local size, mtime_ns = bounds.integer(info.size), decimal(info.mtime_ns)
    if size == nil or size < 0 or mtime_ns == nil then return nil end
    return {dev = decimal(info.dev), ino = decimal(info.ino), size = size, ctime_ns = decimal(info.ctime_ns), mtime_ns = mtime_ns}
end

-- The identity of a file unchanged for longer than GRANULE_NS, or nil.
function M.settled(info: Info, started_ns: integer): Identity?
    local identity = M.observed(info)
    if not identity then return nil end
    local changed = whole(info.ctime_ns) or whole(info.mtime_ns)
    if changed == nil or changed >= started_ns - M.GRANULE_NS then return nil end
    return identity
end

-- The identity a plan carries, when complete.
function M.pinned(identity: Identity?): types.ExecutableIdentity?
    if not identity then return nil end
    local dev, ino, ctime_ns = identity.dev, identity.ino, identity.ctime_ns
    if not dev or not ino or not ctime_ns then return nil end
    return {dev = dev, ino = ino, size = identity.size, ctime_ns = ctime_ns, mtime_ns = identity.mtime_ns}
end

function M.same(left: Identity?, right: Identity?): boolean
    if left == nil or right == nil then return false end
    return left.dev == right.dev and left.ino == right.ino and left.size == right.size
        and left.ctime_ns == right.ctime_ns and left.mtime_ns == right.mtime_ns
end

local function text(value: unknown): string?
    if type(value) == "string" then return value end
    return nil
end

function M.find(db: sql.DB, key: string, identity: Identity): unknown
    local rows = db:query("SELECT dev, ino, size, ctime_ns, mtime_ns, measurement FROM bee_placement_executable_measurements WHERE key_digest = ?", {key})
    local row = rows and rows[1]
    if not row then return nil end
    local size, mtime_ns = bounds.integer(row.size), text(row.mtime_ns)
    if size == nil or mtime_ns == nil or type(row.measurement) ~= "string" then return nil end
    local recorded: Identity = {dev = text(row.dev), ino = text(row.ino), size = size, ctime_ns = text(row.ctime_ns), mtime_ns = mtime_ns}
    if not M.same(recorded, identity) then return nil end
    local decoded, decode_error = json.decode(row.measurement)
    if decode_error then return nil end
    return decoded
end

-- Replaces the measurement of an earlier version.
function M.record(db: sql.DB, key: string, path: string, identity: Identity, measurement: unknown): string?
    local encoded, encode_error = json.encode(measurement)
    if not encoded then return "measurement cannot be encoded: " .. tostring(encode_error) end
    local _, err = db:execute("INSERT INTO bee_placement_executable_measurements (key_digest, path, dev, ino, size, ctime_ns, mtime_ns, measurement, measured_at) " ..
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(key_digest) DO UPDATE SET path = excluded.path, dev = excluded.dev, ino = excluded.ino, " ..
        "size = excluded.size, ctime_ns = excluded.ctime_ns, mtime_ns = excluded.mtime_ns, measurement = excluded.measurement, measured_at = excluded.measured_at",
        {key, path, identity.dev or sql.NULL, identity.ino or sql.NULL, identity.size, identity.ctime_ns or sql.NULL, identity.mtime_ns, encoded, time.now():format_rfc3339()})
    if err then return tostring(err) end
    return nil
end

-- A content-addressed subject such as an image ID is its own identity and its row
-- carries no file stamps.
function M.find_addressed(db: sql.DB, key: string): unknown
    local rows = db:query("SELECT measurement FROM bee_placement_executable_measurements WHERE key_digest = ? AND dev IS NULL AND ino IS NULL AND ctime_ns IS NULL", {key})
    local row = rows and rows[1]
    if not row or type(row.measurement) ~= "string" then return nil end
    local decoded, decode_error = json.decode(row.measurement)
    if decode_error then return nil end
    return decoded
end

function M.record_addressed(db: sql.DB, key: string, address: string, measurement: unknown): string?
    return M.record(db, key, address, {size = 0, mtime_ns = "0"}, measurement)
end

function M.open(): (sql.DB?, string?)
    return node_database.open()
end

return M
