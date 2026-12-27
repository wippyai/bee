-- SPDX-License-Identifier: MIT
local runner = require("runner")
local executor = require("executor")
return {main = function(attempt_id: string, starter: string, reply_topic: string, gateway_binding: string?, materialization_key: string?)
    return runner.main(attempt_id, starter, reply_topic, gateway_binding, materialization_key, executor)
end}
