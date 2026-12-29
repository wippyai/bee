-- MIT. Committed changes of attempt rows for waiting callers. An ended stream
-- reports that the node's change capture did.
local cdc = require("cdc")
local channel = require("channel")
local M = {}
M.BUFFER = 1024
type Feed = {updates: channel.Channel<unknown>, close: () -> ()}
local function feed(tables: {string}, ops: {string}): Feed
    local stream = assert(cdc.stream("bee:changes", {tables = tables, ops = ops, buffer = M.BUFFER}))
    return {updates = assert(stream:channel()), close = function() stream:close() end}
end
function M.open(): Feed return feed({"bee_attempts"}, {"update"}) end
-- Tables an attempt rests on: a revoked grant or replaced credential ends attempts
-- and supervision stops them.
M.AUTHORITY = {tables = {"bee_approval_grants", "bee_secret_sources", "bee_secret_values"}, ops = {"update", "delete"}}
function M.authority(): Feed return feed(M.AUTHORITY.tables, M.AUTHORITY.ops) end
return M
