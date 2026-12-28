-- SPDX-License-Identifier: MIT
-- A process that raises the sentinels: as a runner before its claim, or when a
-- question reaches it.
local process = require("process")
local sentinels = require("sentinels")
local protocol = require("protocol")
local M = {}
function M.main(_: string)
    error(sentinels.cause(), 0)
end
function M.asked(owner: string)
    local controls = assert(process.listen(protocol.TOPIC_CONTROL, {message = true}))
    assert(process.send(owner, "bee.test.crashing.ready", {}))
    assert((controls:receive()))
    error(sentinels.cause(), 0)
end
return M
