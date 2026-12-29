-- SPDX-License-Identifier: MIT
-- Service failures from supervisor updates: a failure or error exit holds an
-- error, a clean exit finished.
local hash = require("hash")
local M = {}
-- Distinguishes one start from the next.
type State = {id: string, status: string, details: string?, run: string?}
-- Keeps the error digest only.
type Observed = {status: string, failed: boolean, digest: string?, run: string?}
type Seen = {[string]: Observed}
type Verdict = {record: boolean, announce: boolean}

-- Records an error once per run and on change; announces unless stopping.
function M.observe(seen: Seen, state: State): Verdict
    local failed = state.status == "failed" or (state.status == "exited" and state.details ~= nil)
    local previous = seen[state.id]
    local digest = state.details and assert(hash.sha256(state.details)) or nil
    seen[state.id] = {status = state.status, failed = failed, digest = digest, run = state.run}
    if not failed then return {record = false, announce = false} end
    if previous and previous.failed and previous.run == state.run then
        return {record = previous.digest ~= digest, announce = false}
    end
    return {record = true, announce = previous == nil or previous.status ~= "stopping"}
end

function M.forget(seen: Seen, id: string)
    seen[id] = nil
end
return M
