-- MIT. The committed changes of attempt rows, for a caller that waits on an
-- attempt. A stream holds a bounded backlog and ends when its reader falls
-- behind; renew opens the next one, and the caller reads its row again.
local cdc = require("cdc")
local channel = require("channel")
local M = {}
type Feed = {updates: channel.Channel<unknown>, renew: () -> (), close: () -> ()}
function M.open(): Feed
    local function follow() return assert(cdc.stream("bee:changes", {tables = {"bee_attempts"}, ops = {"update"}})) end
    local stream = follow()
    local feed: Feed = {updates = assert(stream:channel()), renew = function() end, close = function() stream:close() end}
    feed.renew = function()
        stream:close()
        stream = follow()
        feed.updates = assert(stream:channel())
    end
    return feed
end
return M
