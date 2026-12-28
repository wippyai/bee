-- SPDX-License-Identifier: MIT
-- The native executor, failing where the attempt's environment says with a
-- cause that carries the sentinels.
local exec = require("exec")
local executors = require("executor")
local sentinels = require("sentinels")
local M = {}
function M.executor(): executors.Executor
    local broken = {}
    for name, value in pairs(executors) do broken[name] = value end
    broken.prepare = function(_: unknown, spec: {environment: {[string]: string}}, _: unknown, _: boolean)
        local fault = spec.environment.BEE_TEST_FAULT
        if fault == "raise" then error(sentinels.cause(), 0) end
        local runtime = {
            release = function() end,
            exec = function()
                if fault == "exec_refused" then return nil, sentinels.cause() end
                return {stdout_stream = function() return nil end, stderr_stream = function() return nil end,
                    start = function() return false, sentinels.cause() end, close = function() end}
            end,
            terminal = function() return nil, sentinels.cause() end,
        }
        return {runtime = (runtime :: unknown) :: exec.Executor, argv = {"sh"}, options = {env = {}}}, nil
    end
    return broken :: executors.Executor
end
return M
