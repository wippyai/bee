-- SPDX-License-Identifier: MIT
-- The window constructor per admitted placement binding, shared by the Agents app
-- and the retained presentation executor.
local native = require("window")
local docker = require("docker_window")
local M = {}
function M.constructors()
    return {
        ["bee.placement.native.binding:binding"] = native.open,
        ["bee.placement.docker.binding:binding"] = docker.open,
    }
end
return M
