-- SPDX-License-Identifier: MIT
local process = require("process")
local ctx = require("ctx")
local bounds = require("bounds")
local controllers = require("controllers")

local function attempt_of(payload: unknown?): unknown
    local point = bounds.object(payload)
    return point and point.attempt_id
end

local points: {[string]: (unknown?) -> unknown} = {}

-- A registered controller orders the owner's cleanup and may refuse it.
points["bee.placement.docker.binding.methods.cleanup_loaded"] = function(payload: unknown?): unknown
    local controller = process.registry.lookup("bee.test.docker.cleanup", process.registry.LOCAL)
    if not controller then return nil end
    local release = assert(process.listen("bee.test.docker.cleanup.release", {message = true}))
    assert(process.send(tostring(controller), "bee.test.docker.cleanup", {attempt_id = attempt_of(payload)}))
    local response = assert((release:receive()))
    assert(tostring(response:from()) == tostring(controller), "cleanup gate released by another process")
    process.unlisten(release)
    local decision = bounds.object(response:payload():data())
    if decision and decision.fail == true then return "fixture cleanup refusal" end
    return nil
end

points["bee.placement.docker.binding.methods.cleanup_observed"] = function(payload: unknown?): unknown
    local controller = ctx.get("bee.test.docker.cleanup.snapshot")
    if type(controller) ~= "string" then return nil end
    return {controller = controller, report = "bee.test.docker.cleanup.snapshot", release = "bee.test.docker.cleanup.resume", payload = {attempt_id = attempt_of(payload)}}
end

-- A registered observer learns that a supervision pass left an ended
-- attempt's container to the runner that still holds it.
points["bee.placement.docker.binding.methods.cleanup_awaits_runner"] = function(payload: unknown?): unknown
    controllers.notify("bee.test.docker.runner_held", nil, {attempt_id = attempt_of(payload)})
    return nil
end

-- A registered controller holds the supervision owner at the end of a pass.
points["bee.placement.docker.binding.methods.swept"] = function(): unknown
    return controllers.registered("bee.test.docker.sweep", "bee.test.docker.sweep.release", nil, {})
end

points["bee.placement.docker.binding.methods.cleanup_failure_recorded"] = function(): unknown
    return controllers.registered("bee.test.docker.cleanup.outcome", "bee.test.docker.cleanup.continue", nil, {})
end

-- A registered controller stands in for the Docker network with a bridge address
-- the gateway listener cannot bind.
points["bee.placement.docker.service.environment.provisioned"] = function(): unknown
    if not process.registry.lookup("bee.test.docker.refused_gateway", process.registry.LOCAL) then return nil end
    return "sk-bee-sentinel-docker-listener-7a10.invalid:0"
end

return points
