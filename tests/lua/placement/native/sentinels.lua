-- SPDX-License-Identifier: MIT
local M = {}
M.CREDENTIAL = "sk-bee-sentinel-credential-7f3a"
M.ENVIRONMENT = "BEE_SENTINEL_VARIABLE=sentinel-environment-91c2"
M.ARGUMENT = "--api-key=sentinel-argument-44d8"
M.LONG = "sentinel-long " .. string.rep("€", 2000)
function M.cause(): string
    return "refused " .. M.CREDENTIAL .. " " .. M.ENVIRONMENT .. " " .. M.ARGUMENT .. " " .. M.LONG
end
function M.leaked(text: string): string?
    for _, part in ipairs({M.CREDENTIAL, M.ENVIRONMENT, M.ARGUMENT, "sentinel", "€"}) do
        if text:find(part, 1, true) then return part end
    end
    return nil
end
return M
