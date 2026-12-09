-- MIT. The end of a retained managed window: its executor returns the receipt
-- as its process result, and the session owner, which holds the window's
-- screen, settles it with the last screen lines.
local funcs = require("funcs")
local tty = require("tty")
local bounds = require("bounds")
local M = {}
M.MAX_LINES = 20
-- The thread store bounds a receipt fault message to this many bytes.
M.MAX_MESSAGE_BYTES = 4096

type Request = {[string]: unknown}
type Result = {window_receipt: Request}

function M.result(request: Request): Result
    return {window_receipt = request}
end

-- screen_tail: the last non-empty lines of a screen, without styling or
-- trailing blanks.
function M.screen_tail(rows: {string}, limit: integer?): {string}
    local tail: {string} = {}
    local maximum = limit or M.MAX_LINES
    for index = #rows, 1, -1 do
        local line = tty.text.plain(rows[index]):gsub("%s+$", "")
        if line ~= "" then table.insert(tail, 1, line) end
        if #tail >= maximum then break end
    end
    return tail
end

-- with_screen appends the screen tail to a receipt message, dropping the
-- oldest lines until the message fits its bound.
function M.with_screen(message: string, rows: {string}): string
    local tail = M.screen_tail(rows)
    while #tail > 0 do
        local joined = message .. "\nLast screen lines:\n" .. table.concat(tail, "\n")
        if #joined <= M.MAX_MESSAGE_BYTES then return joined end
        table.remove(tail, 1)
    end
    return message
end

-- settle commits the receipt an exited executor returned, carrying the last
-- lines of the screen it drew. A process result without a receipt is a
-- window that settled its own work.
function M.settle(exit_result: unknown, rows: {string}): (boolean, string?)
    local result = bounds.object(exit_result)
    local value = result and bounds.object(result.value)
    local request = value and bounds.object(value.window_receipt)
    if not request then return true, nil end
    local receipt = bounds.object(request.receipt)
    local fault = receipt and bounds.object(receipt.error)
    local message = fault and bounds.text(fault.message, M.MAX_MESSAGE_BYTES)
    if not receipt or not fault or not message then return false, "window receipt is malformed" end
    fault.message = M.with_screen(message, rows)
    local raw, call_error = funcs.call("bee.threads.binding:receipt", request)
    if call_error then return false, tostring(call_error) end
    local reply = bounds.object(raw)
    if not reply then return false, "window receipt returned no reply" end
    if reply.ok ~= true then
        local refused = bounds.object(reply.error)
        return false, tostring(refused and refused.code or "INTERNAL") .. ": " .. tostring(refused and refused.message or "receipt refused")
    end
    return true, nil
end

return M
