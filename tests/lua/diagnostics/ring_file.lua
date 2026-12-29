-- SPDX-License-Identifier: MIT
local fs = require("fs")
local M = {}
M.FILE = "ring.json"

function M.files(): fs.FS
    return assert(fs.get("bee:diagnostics_files"))
end

function M.content(): string?
    local files = M.files()
    if not files:exists(M.FILE) then return nil end
    return tostring(assert(files:readfile(M.FILE)))
end

function M.put(content: string?)
    local files = M.files()
    if content then assert(files:writefile(M.FILE, content))
    elseif files:exists(M.FILE) then assert(files:remove(M.FILE)) end
end

function M.obstruct(): () -> ()
    local files, held = M.files(), M.content()
    M.put(nil)
    assert(files:mkdir(M.FILE))
    return function()
        assert(files:remove(M.FILE))
        M.put(held)
    end
end

return M
