-- SPDX-License-Identifier: MIT
-- Seam points where a test composition observes or steers a component.
--
-- Components call seam by name; bee.process:seams links the default passthrough
-- (call nil, hold immediately, time.after) and tests bind their own.
-- binds the requirement to its own library with the same functions.
local time = require("time")
local channel = require("channel")

local M = {}

-- A value the point reads, or nil.
function M.call(point: string, payload: unknown?): unknown
    return nil
end

-- Holds until released; the second result reports cancellation.
function M.hold(point: string, payload: unknown?, lifecycle: channel.Channel<any>?): (unknown, boolean)
    return nil, false
end

function M.after(point: string, duration: string, payload: unknown?): channel.Channel<any>
    return time.after(duration)
end

function M.now(point: string, payload: unknown?): time.Time
    return time.now()
end

return M
