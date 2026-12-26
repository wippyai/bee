-- MIT. The broad authority a request asks the person for: one plain statement
-- each, listed whole on every surface that asks. A list no surface can show
-- whole is malformed, and a malformed list is never approved.
local bounds = require("bounds")
local M = {}
M.MAX_ITEMS = 256
M.MAX_BYTES = 4096

function M.items(raw: unknown): ({string}?, string?)
    if raw == nil then return {}, nil end
    return bounds.unique_lines(raw, "broad", M.MAX_ITEMS, M.MAX_BYTES)
end

return M
