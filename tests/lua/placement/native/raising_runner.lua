-- SPDX-License-Identifier: MIT
-- The real runner with an executor that raises.
local runner = require("runner")
local raising = require("raising")
return {main = function(attempt_id: string, starter: string, reply_topic: string, gateway_binding: string?, key: string?)
    return runner.main(attempt_id, starter, reply_topic, gateway_binding, key, raising.executor())
end}
