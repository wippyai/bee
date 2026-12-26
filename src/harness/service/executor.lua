-- MIT. The session owner supplies the terminal grant and what its window was
-- asked to start; the recorded placement binding selects the window
-- constructor, as in the Agents app.
local runtime = require("runtime")
local windows = require("windows")
local part_request = require("part_request")
return {main = function(value: unknown, operation_key: string, request: part_request.Request?)
    return runtime.main(value, windows.constructors(), true, operation_key, request)
end}
