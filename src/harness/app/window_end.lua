-- MIT. End of a retained managed window: the executor returns the receipt and
-- the session owner settles it with the last screen lines. A refused detach is
-- raised after the commit; placement supervision reports it to Sessions.
local funcs = require("funcs")
local tty = require("tty")
local bounds = require("bounds")
local M = {}
M.MAX_LINES = 20
-- Receipt fault message bound of the thread store.
M.MAX_MESSAGE_BYTES = 4096

type Request = {[string]: unknown}
type Result = {window_receipt: Request, detach_error: string?}

function M.result(request: Request, detach_error: string?): Result
    return {window_receipt = request, detach_error = detach_error}
end

function M.screen_tail(rows: {string}): {string}
    local tail: {string} = {}
    for index = #rows, 1, -1 do
        local line = tty.text.plain(rows[index]):gsub("%s+$", "")
        if line ~= "" then table.insert(tail, 1, line) end
        if #tail >= M.MAX_LINES then break end
    end
    return tail
end

-- Drops the oldest screen lines until the message fits.
function M.with_screen(message: string, rows: {string}): string
    local tail = M.screen_tail(rows)
    while #tail > 0 do
        local joined = message .. "\nLast screen lines:\n" .. table.concat(tail, "\n")
        if #joined <= M.MAX_MESSAGE_BYTES then return joined end
        table.remove(tail, 1)
    end
    return message
end

-- A result without a receipt is a window that settled its own work.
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
    if value and value.detach_error ~= nil then return false, "session detach refused: " .. tostring(value.detach_error) end
    return true, nil
end

return M
