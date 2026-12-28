-- SPDX-License-Identifier: MIT
-- The ring's file as a suite finds, breaks and restores it.
local fs = require("fs")
local M = {}
M.FOLDER = "diagnostics"
M.FILE = "diagnostics/ring.json"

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
    if not files:stat(M.FOLDER) then assert(files:mkdir(M.FOLDER)) end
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

-- occupy puts a file where the folder is; the returned function restores both.
function M.occupy(): () -> ()
    local files, held = M.files(), M.content()
    M.put(nil)
    assert(files:remove(M.FOLDER))
    assert(files:writefile(M.FOLDER, "not a folder"))
    return function()
        assert(files:remove(M.FOLDER))
        M.put(held)
    end
end
return M
