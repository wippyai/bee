-- MIT. Closes a desktop as a watching display does: the display asks the
-- person to confirm and relays the Enter that confirms it.
local system = require("system")
local client = require("client")

local M = {}

function M.close(desktop: string): ({[string]: unknown}?, string?)
    local node = assert(system.node.id())
    local review, review_error = client.call(node, "desktop_confirmation", {id = desktop})
    if not review then return nil, review_error end
    return client.call(node, "desktop_close", {id = desktop, approval_id = review.approval_id, gesture = "enter"})
end

return M
