-- SPDX-License-Identifier: MIT
-- The real runner with a failing executor.
local runner = require("runner")
local unsafe = require("unsafe")
local M = {}
function M.main(attempt_id: string, starter: string, reply_topic: string, gateway_binding: string?, key: string?)
    return runner.main(attempt_id, starter, reply_topic, gateway_binding, key, unsafe.executor())
end
function M.unclaiming(attempt_id: string, starter: string, reply_topic: string)
    return runner.main(attempt_id, starter, reply_topic, nil, nil, unsafe.unclaiming())
end
return M
