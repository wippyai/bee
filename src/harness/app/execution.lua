-- SPDX-License-Identifier: MIT
-- Constructors run in the app actor that owns the broker terminal grant; the
-- admitted placement binding selects one.
local runtime = require("runtime")
local windows = require("windows")

return {main = function(value: unknown)
    return runtime.main(value, windows.constructors())
end}
