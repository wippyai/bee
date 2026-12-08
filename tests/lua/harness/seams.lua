-- SPDX-License-Identifier: MIT
local process = require("process")
local ctx = require("ctx")
local bounds = require("bounds")
local measure_clock = require("measure_clock")
local controllers = require("controllers")

return {
    ["bee.harness.app.picker.waiting"] = function(payload: unknown?): unknown
        controllers.notify("bee.test.harness.app.waiting", nil, payload)
        return nil
    end,
    ["bee.harness.launch.configuration.delivered"] = function(payload: unknown?): unknown
        controllers.notify("bee.test.configuration.delivered", nil, payload)
        return nil
    end,
    ["bee.harness.service.carrier.step"] = function(payload: unknown?): unknown
        local point = bounds.object(payload)
        if point and type(point.controller) == "string" and ctx.get("bee.test.carrier.progress") == true then
            assert(process.send(point.controller, "bee.test.carrier.progress", point.step))
        end
        return nil
    end,
    ["bee.harness.service.carrier.wake"] = function(payload: unknown?): unknown
        local point = bounds.object(payload)
        if point and type(point.controller) == "string" and (ctx.get("bee.test.carrier.wakes") == true or ctx.get("bee.test.carrier.progress") == true) then
            assert(process.send(point.controller, "bee.test.carrier.wake", point.reason))
        end
        return nil
    end,
    ["bee.harness.launch.measure"] = function(): unknown
        return measure_clock.instant
    end,
}
