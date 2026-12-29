-- MIT. The session owner supplies the terminal grant and window request; the
-- placement binding selects the constructor.
local runtime = require("runtime")
local windows = require("windows")
local part_request = require("part_request")
return {main = function(value: unknown, operation_key: string, request: part_request.Request?)
    return runtime.main(value, windows.constructors(), true, operation_key, request)
end}
