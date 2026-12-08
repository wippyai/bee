-- SPDX-License-Identifier: MIT
local registry = require("registry")
local M = {}
local latest: registry.Snapshot? = nil
local latest_id: number? = nil

-- current: the current registry, as one pinned snapshot for as long as the
-- registry stays at one version, so work memoized per pin serves every caller
-- of that version.
function M.current(): (registry.Snapshot?, string?)
    local pinned, pin_error = registry.snapshot()
    if pin_error or not pinned then return nil, tostring(pin_error or "registry snapshot is unavailable") end
    local version = pinned:version()
    local id: unknown = version and version:id()
    if type(id) ~= "number" then return pinned, nil end
    if latest and latest_id == id then return latest, nil end
    latest, latest_id = pinned, id
    return pinned, nil
end

return M
