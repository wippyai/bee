-- MIT. JSONL line framing over fragmented chunks; an oversized line is an error.
local vocabulary = require("vocabulary")
local M = {}
M.MAX_FRAME_BYTES = 1048576
-- Callers checkpointing the carry pass their storage bound.
function M.new(limit: integer?): vocabulary.Framer
    local bound = M.MAX_FRAME_BYTES
    if limit and limit > 0 and limit < bound then bound = limit end
    return {carry = "", frames = 0, overflow = false, limit = bound}
end
-- Returns completed lines; an oversized frame poisons until reset.
function M.feed(framer: vocabulary.Framer, chunk: string): ({string}?, string?)
    if framer.overflow then return nil, "frame exceeds " .. tostring(framer.limit) .. " bytes" end
    local lines: {string} = {}
    local data = framer.carry .. chunk
    local start = 1
    while true do
        local newline = data:find("\n", start, true)
        if not newline then break end
        local line = data:sub(start, newline - 1)
        if line:sub(-1) == "\r" then line = line:sub(1, -2) end
        if #line > framer.limit then
            framer.overflow = true
            framer.carry = ""
            return nil, "frame exceeds " .. tostring(framer.limit) .. " bytes"
        end
        if #line > 0 then
            lines[#lines + 1] = line
            framer.frames = framer.frames + 1
        end
        start = newline + 1
    end
    framer.carry = data:sub(start)
    if #framer.carry > framer.limit then
        framer.overflow = true
        framer.carry = ""
        return nil, "frame exceeds " .. tostring(framer.limit) .. " bytes"
    end
    return lines, nil
end
-- Reports a trailing partial line.
function M.finish(framer: vocabulary.Framer): (string?, string?)
    if framer.overflow then return nil, "frame exceeds " .. tostring(framer.limit) .. " bytes" end
    if #framer.carry == 0 then return nil, nil end
    local partial = framer.carry
    framer.carry = ""
    return partial, nil
end
return M
