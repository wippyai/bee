-- SPDX-License-Identifier: MIT
-- The daemon's event stream: a message to the owner on bee.test.docker.event
-- reports one container event, or ends the stream when it carries ended. The
-- stream announces itself to a test that registers bee.test.docker.watching,
-- and to the supervision controller in the order of its supervision reports.
local process = require("process")
local channel = require("channel")
local M = {}
function M.events(sink: channel.Channel<string>): ((() -> ())?, string?)
    local reports = assert(process.listen("bee.test.docker.event", {message = true}))
    coroutine.spawn(function()
        while true do
            local report = reports:receive()
            if not report then break end
            local value = report:payload():data()
            if type(value) == "table" and value.ended == true then sink:send(""); break end
            sink:send("0123456789ab")
        end
    end)
    local watcher = process.registry.lookup("bee.test.docker.watching", process.registry.LOCAL)
    if watcher then assert(process.send(tostring(watcher), "bee.test.docker.watching", {})) end
    local controller = process.registry.lookup("bee.test.docker.revoked", process.registry.LOCAL)
    if controller then assert(process.send(tostring(controller), "bee.test.docker.stopped", {opened = true})) end
    return function() process.unlisten(reports) end, nil
end
return M
