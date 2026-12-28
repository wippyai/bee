-- SPDX-License-Identifier: MIT
-- What the supervisor's updates say about a service's failures. A service that
-- failed, or exited with an error, holds an error; one that exited without an
-- error finished its work.
local hash = require("hash")
local M = {}
-- run tells one start of a service from the next.
type State = {id: string, status: string, details: string?, run: string?}
-- What is remembered of a service: no text of its error, only its digest.
type Observed = {status: string, failed: boolean, digest: string?, run: string?}
type Seen = {[string]: Observed}
type Verdict = {record: boolean, announce: boolean}

-- observe takes the state one supervisor update reports. An error is recorded
-- once per run of a service, and again when its text changes. It is announced
-- when the service reaches it, unless the service was stopping.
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

-- forget drops a service the supervisor removes.
function M.forget(seen: Seen, id: string)
    seen[id] = nil
end
return M
