-- SPDX-License-Identifier: MIT
-- The ring's file as a suite finds, breaks and restores it.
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

-- put leaves the file holding content, or absent.
function M.put(content: string?)
    local files = M.files()
    if content then assert(files:writefile(M.FILE, content))
    elseif files:exists(M.FILE) then assert(files:remove(M.FILE)) end
end

-- obstruct puts a folder where the file is written, so no write lands; the
-- returned function restores the file.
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
