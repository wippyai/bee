-- SPDX-License-Identifier: MIT
-- The native executor, failing where the attempt's environment says with a
-- cause that carries the sentinels.
local exec = require("exec")
local channel = require("channel")
local executors = require("executor")
local sentinels = require("sentinels")
local M = {}
function M.executor(): executors.Executor
    local broken = {}
    for name, value in pairs(executors) do broken[name] = value end
    broken.prepare = function(_: unknown, spec: {environment: {[string]: string}}, _: unknown, _: boolean)
        local fault = spec.environment.BEE_TEST_FAULT
        if spec.environment.BEE_TEST_KIND == "docker" then broken.kind = "docker" end
        if fault == "raise" then error(sentinels.cause(), 0) end
        local runtime = {
            release = function() end,
            exec = function()
                if fault == "exec_refused" then return nil, sentinels.cause() end
                return {stdout_stream = function() return nil end, stderr_stream = function() return nil end,
                    start = function() return false, sentinels.cause() end, close = function() end}
            end,
            terminal = function()
                if fault ~= "terminal_raises" then return nil, sentinels.cause() end
                return {pid = function() return 1 end, close = function() return true end, done = function() return channel.new(1) end,
                    status = function() return "running" end, send = function() error(sentinels.cause(), 0) end}
            end,
        }
        return {runtime = (runtime :: unknown) :: exec.Executor, argv = {"sh"}, options = {env = {}}}, nil
    end
    return broken :: executors.Executor
end
-- unclaiming is the native executor, raising when the claim names it.
function M.unclaiming(): executors.Executor
    local broken = {}
    for name, value in pairs(executors) do
        if name ~= "binding" then broken[name] = value end
    end
    setmetatable(broken, {__index = function() error(sentinels.cause(), 0) end})
    return broken :: executors.Executor
end
return M
