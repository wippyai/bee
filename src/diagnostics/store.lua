-- SPDX-License-Identifier: MIT
-- The raw causes of failures, kept on the node for the person: one file
-- holding a ring of the newest entries, each bounded in bytes, keyed by the
-- subject that failed. label and reason are lines Bee writes to name what
-- failed and how; cause is the raw text.
--
-- The file has one writer at a time: every change goes through
-- bee.diagnostics:record, which runs on a single worker. A write replaces the
-- file in one rename, so a reader sees one whole ring.
local fs = require("fs")
local json = require("json")
local time = require("time")
local logger = require("logger")
local diagnostic_text = require("diagnostic_text")
local utf8_text = require("utf8_text")
local bounds = require("bounds")
local M = {}
M.RESOURCE = "bee:diagnostics_files"
M.FILE = "ring.json"
M.MAX_ENTRIES = 256
M.MAX_CAUSE_BYTES = 4096
M.MAX_LINE_BYTES = 160
M.MAX_STAGE_BYTES = 64
-- The largest file a ring takes. JSON writes a byte of text in six at most;
-- an entry's text is its kind, id, stage, label, reason and cause, and 200
-- bytes hold its field names, numbers and punctuation.
local MAX_ENTRY_BYTES = 6 * (#"attempt" + bounds.MAX_ID_BYTES + M.MAX_STAGE_BYTES + 2 * M.MAX_LINE_BYTES
    + M.MAX_CAUSE_BYTES) + 200
M.MAX_FILE_BYTES = M.MAX_ENTRIES * MAX_ENTRY_BYTES + 128
-- recorded_at is in milliseconds since the Unix epoch.
type Entry = {kind: string, id: string, stage: string, label: string, reason: string, recorded_at: integer, cause: string,
    truncated: boolean}
type Stored = {seq: integer, kind: string, id: string, stage: string, label: string, reason: string, recorded_at: integer,
    cause: string, truncated: boolean}
-- entries are oldest first. last is the newest sequence number given, opened
-- the newest one the person has been shown.
type Ring = {last: integer, opened: integer, entries: {Stored}}
type Failure = {stage: string, label: string, reason: string, cause: string}
type Subject = {kind: string, id: string}
local KINDS = {attempt = true, service = true, app = true}

function M.subject(kind: unknown, id: unknown): Subject?
    if type(kind) ~= "string" or not KINDS[kind] then return nil end
    local named = bounds.id(id)
    if not named then return nil end
    return {kind = kind, id = named}
end

local function empty(): Ring
    return {last = 0, opened = 0, entries = {}}
end

local function decode(content: string): Ring?
    local value = bounds.object(json.decode(content))
    if not value then return nil end
    local last, opened = bounds.count(value.last), bounds.count(value.opened)
    local rows = bounds.array(value.entries, M.MAX_ENTRIES)
    if not last or not opened or not rows then return nil end
    local ring: Ring = {last = last, opened = opened, entries = {}}
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        if not row then return nil end
        local seq, recorded_at = bounds.count(row.seq), bounds.count(row.recorded_at)
        local kind, id, stage, label, reason, cause = row.kind, row.id, row.stage, row.label, row.reason, row.cause
        if not seq or not recorded_at or type(kind) ~= "string" or type(id) ~= "string" or type(stage) ~= "string"
            or type(label) ~= "string" or type(reason) ~= "string" or type(cause) ~= "string" then return nil end
        ring.entries[#ring.entries + 1] = {seq = seq, kind = kind, id = id, stage = stage, label = label, reason = reason,
            recorded_at = recorded_at, cause = cause, truncated = row.truncated == true}
    end
    return ring
end

local function volume(): (fs.FS?, string?)
    local found, err = fs.get(M.RESOURCE)
    if not found then return nil, "diagnostics folder: " .. tostring(err) end
    return found, nil
end

-- listed reports whether the folder holds the ring's name, which a link out of
-- the folder does although the volume refuses to stat it.
local function listed(files: fs.FS): boolean
    local found = false
    for held in files:readdir(".") do found = found or held.name == M.FILE end
    return found
end

-- read takes the file's bytes, never more than the largest ring.
local function read(files: fs.FS, size: integer): (string?, string?)
    if size > M.MAX_FILE_BYTES then return nil, "the diagnostics file is larger than a ring" end
    local file = files:open(M.FILE, "r")
    if not file then return nil, "the diagnostics file cannot be read" end
    local content = file:read(size + 1)
    file:close()
    if not content then return nil, "the diagnostics file cannot be read" end
    return tostring(content), nil
end

-- load reads the ring. A file that is missing is an empty ring. One that
-- cannot be read or decoded, or is larger than any ring, is a problem.
local function load(files: fs.FS): (Ring?, string?)
    local info = files:stat(M.FILE)
    if not info then
        if listed(files) then return nil, "the diagnostics file cannot be read" end
        return empty(), nil
    end
    local content, read_error = read(files, math.floor(info.size))
    if not content then return nil, read_error end
    local ring = decode(content)
    if not ring then return nil, "the diagnostics file cannot be decoded" end
    return ring, nil
end

-- save replaces the file. It is made through the owner-only volume, so only
-- its owner reads it.
local function save(files: fs.FS, ring: Ring): (boolean, string?)
    local encoded = json.encode(ring)
    if not encoded then return false, "the ring cannot be encoded" end
    local written, write_error = files:writefile(M.FILE, encoded, {atomic = true})
    if not written then return false, "diagnostics file: " .. tostring(write_error) end
    return true, nil
end

-- lines keeps the line structure of a cause.
local function lines(value: string): string
    local kept: {string} = {}
    for line in (value .. "\n"):gmatch("(.-)\n") do kept[#kept + 1] = diagnostic_text.line(line) end
    return table.concat(kept, "\n")
end

local function bounded_line(value: string): string
    return utf8_text.cut(diagnostic_text.line(value), M.MAX_LINE_BYTES)
end

-- append adds one cause and drops the oldest beyond the ring's size. A ring
-- that cannot be used is replaced, which the log says without any of its
-- content. A failure it answers carries no text of the cause.
function M.append(subject: Subject, failure: Failure): (boolean, string?)
    local files, volume_error = volume()
    if not files then return false, volume_error end
    local held, problem = load(files)
    local ring = held or empty()
    ring.last = ring.last + 1
    local cause = lines(failure.cause)
    local kept = utf8_text.cut(cause, M.MAX_CAUSE_BYTES)
    ring.entries[#ring.entries + 1] = {seq = ring.last, kind = subject.kind, id = subject.id, stage = failure.stage,
        label = bounded_line(failure.label), reason = bounded_line(failure.reason),
        recorded_at = math.floor(time.now():unix_nano() / 1000000), cause = kept, truncated = #kept < #cause}
    while #ring.entries > M.MAX_ENTRIES do table.remove(ring.entries, 1) end
    local saved, save_error = save(files, ring)
    if saved and problem then logger:warn("The diagnostics file could not be used and was replaced") end
    return saved, save_error
end

-- open_to notes that the person has been shown everything up to seq.
function M.open_to(seq: integer): (boolean, string?)
    local files, volume_error = volume()
    if not files then return false, volume_error end
    local ring, problem = load(files)
    if not ring then return false, problem end
    if seq <= ring.opened then return true, nil end
    ring.opened = math.floor(math.min(seq, ring.last))
    return save(files, ring)
end

-- recent is what the ring holds, newest first, and the newest sequence number
-- among it.
function M.recent(): ({Entry}?, integer?, string?)
    local files, volume_error = volume()
    if not files then return nil, nil, volume_error end
    local ring, problem = load(files)
    if not ring then return nil, nil, problem end
    local entries: {Entry} = {}
    for index = #ring.entries, 1, -1 do
        local held = ring.entries[index]
        entries[#entries + 1] = {kind = held.kind, id = held.id, stage = held.stage, label = held.label, reason = held.reason,
            recorded_at = held.recorded_at, cause = held.cause, truncated = held.truncated}
    end
    return entries, ring.last, nil
end

-- unseen reports whether a cause was kept since the person last opened the
-- list. It answers no cause.
function M.unseen(): (boolean?, string?)
    local files, volume_error = volume()
    if not files then return nil, volume_error end
    local ring, problem = load(files)
    if not ring then return nil, problem end
    local newest = ring.entries[#ring.entries]
    return newest ~= nil and newest.seq > ring.opened, nil
end
return M
