-- SPDX-License-Identifier: MIT
-- What the supervisor's updates say about a service's failures. A service that
-- failed, or exited with an error, holds an error; one that exited without an
-- error finished its work.
local M = {}
type State = {id: string, status: string, details: string?}
type Observed = {status: string, failed: boolean, details: string?}
type Seen = {[string]: Observed}
type Verdict = {record: boolean, announce: boolean}

-- observe takes a service's current state. An error is recorded once, when the
-- service reaches it or its text changes, and announced when the service
-- reaches it from starting or running, or is first seen holding it.
function M.observe(seen: Seen, state: State): Verdict
    local failed = state.status == "failed" or (state.status == "exited" and state.details ~= nil)
    local previous = seen[state.id]
    seen[state.id] = {status = state.status, failed = failed, details = state.details}
    if not failed then return {record = false, announce = false} end
    if previous and previous.failed then return {record = previous.details ~= state.details, announce = false} end
    return {record = true, announce = previous == nil or previous.status == "running" or previous.status == "starting"}
end
return M
