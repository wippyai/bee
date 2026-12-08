-- SPDX-License-Identifier: MIT
-- The daemon's event stream: a message to the owner on bee.test.docker.event
-- reports one container event, and the stream announces itself to a test that
-- registers bee.test.docker.watching.
local process = require("process")
local channel = require("channel")
local M = {}
function M.events(sink: channel.Channel<string>): ((() -> ())?, string?)
    local reports = assert(process.listen("bee.test.docker.event", {message = true}))
    coroutine.spawn(function()
        while reports:receive() do sink:send("0123456789ab") end
    end)
    local watcher = process.registry.lookup("bee.test.docker.watching", process.registry.LOCAL)
    if watcher then assert(process.send(tostring(watcher), "bee.test.docker.watching", {})) end
    return function() process.unlisten(reports) end, nil
end
return M
