-- SPDX-License-Identifier: MIT
local process = require("process")
local runs = require("run")
local executors = require("executor")
return {main = function(attempt_id: string, owner: string)
    local ends = assert(process.listen("bee.test.outcome.raise", {message = true}))
    local claimed, _, refused = runs.claim(attempt_id, executors, "claim", "unadopted fixture runner")
    assert(claimed, refused)
    local run: runs.Run = claimed
    assert(process.send(owner, "bee.test.outcome.claimed", {attempt_id = attempt_id}))
    local message = assert((ends:receive()))
    local cause = tostring(message:payload():data())
    runs.settling(run, function() error(cause, 0) end)
end}
