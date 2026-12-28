-- SPDX-License-Identifier: MIT
-- The real runner with the failing executor.
local runner = require("runner")
local unsafe = require("unsafe")
return {main = function(attempt_id: string, starter: string, reply_topic: string, gateway_binding: string?, key: string?)
    return runner.main(attempt_id, starter, reply_topic, gateway_binding, key, unsafe.executor())
end}
