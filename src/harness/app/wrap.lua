-- MIT. Text of the Agents screens as rows that fit.
local tty = require("tty")
local M = {}
-- lines breaks text into rows of at most room cells, at spaces where it can.
function M.lines(value: string, room: integer): {string}
    local out: {string} = {}
    local width = math.floor(math.max(1, room))
    for line in (value .. "\n"):gmatch("(.-)\n") do
        local rest = line:gsub("%c", " ")
        while tty.text.width(rest) > width do
            local piece = tty.text.cut(rest, 0, width)
            local space = rest:sub(#piece + 1, #piece + 1):match("%s") and #piece + 1 or tonumber((piece:match("^.*()%s"))) or 0
            out[#out + 1] = space > 1 and rest:sub(1, space - 1) or piece
            rest = space > 1 and rest:sub(space + 1):gsub("^%s+", "") or rest:sub(#piece + 1)
        end
        out[#out + 1] = rest
    end
    return out
end
return M
