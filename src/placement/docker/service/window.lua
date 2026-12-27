-- SPDX-License-Identifier: MIT
local window = require("window")
local executor = require("executor")
return {open = function(attempt_id: string, options: unknown): (window.Window?, string?)
    return window.open_local(attempt_id, options, executor)
end}
