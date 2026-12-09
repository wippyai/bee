-- SPDX-License-Identifier: MIT
-- Docker supervision: an attempt is live while bee.test.docker.attempt is
-- registered. A pass reports bee.test.docker.stopped to bee.test.docker.revoked
-- while one is live, reports bee.test.docker.pass to bee.test.docker.passes,
-- and, while bee.test.docker.sweep_hold is registered, waits for its release.
local process = require("process")
local M = {}
function M.pending(): boolean
    return process.registry.lookup("bee.test.docker.attempt") ~= nil
end
function M.sweep(): {ok: boolean, value: unknown}
    local observer = process.registry.lookup("bee.test.docker.passes")
    if observer then assert(process.send(tostring(observer), "bee.test.docker.pass", {})) end
    local holder = process.registry.lookup("bee.test.docker.sweep_hold")
    if holder then
        local release = assert(process.listen("bee.test.docker.pass.release", {message = true}))
        assert(process.send(tostring(holder), "bee.test.docker.pass", {}))
        release:receive()
        process.unlisten(release)
    end
    local controller = process.registry.lookup("bee.test.docker.revoked")
    if controller and M.pending() then assert(process.send(tostring(controller), "bee.test.docker.stopped", {})) end
    return {ok = true, value = nil}
end
return M
