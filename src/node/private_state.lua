-- SPDX-License-Identifier: MIT
-- Whether folders may be used as a caller means to, judged against this
-- node's private folders under this function's own policies. It answers
-- allowed or refused and names no private folder.
local bounds = require("bounds")
local security = require("security")
local system = require("system")
local private_paths = require("private_paths")

-- ACTION is held by Bee's own components that route through this check.
local ACTION = "bee.node.private_state.ask"
local RESOURCE = "bee.node:private_state"

local function handle(raw: unknown): {[string]: unknown}
    if not security.can(ACTION, RESOURCE) then return {ok = false, error = "the private state check is Bee's own"} end
    local request = bounds.object(raw)
    local paths = request and bounds.dense_list(request.paths, 128, "paths") or nil
    local mode: private_paths.Mode? = nil
    if request and request.mode == "inside" then mode = "inside"
    elseif request and request.mode == "tree" then mode = "tree"
    elseif request and request.mode == "mask" then mode = "mask" end
    if not request or not paths or not mode or bounds.fields(request, {"paths", "mode"}) then
        return {ok = false, error = "private state request is malformed"}
    end
    local cwd, cwd_error = system.process.cwd()
    if cwd_error or type(cwd) ~= "string" then return {ok = false, error = "the node's working folder is unavailable"} end
    local private, private_error = private_paths.node()
    if not private then return {ok = false, error = private_error} end
    local answers: {private_paths.Answer} = {}
    for index, item in ipairs(paths) do
        if type(item) ~= "string" or item == "" then return {ok = false, error = "private state request is malformed"} end
        local answer, answer_error = private_paths.answer(private_paths.absolute(item, cwd), private, mode, private_paths.EXECUTOR)
        if not answer then return {ok = false, error = answer_error} end
        answers[index] = answer
    end
    return {ok = true, answers = answers}
end

return {handle = handle}
