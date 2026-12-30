-- MIT. Follows one table without passing for it; the first pass asks for a retry.
local process = require("process")
local worker = require("worker")
local function main(suite: string)
    local passes = 0
    worker.run({name = "bee.test.probe_skipped", changes = {"bee_test_probe_skipped"},
        calls = function(): boolean return false end,
        pass = function(): boolean
            passes = passes + 1
            process.send(suite, "bee.test.probe_skipped.pass", passes)
            return passes > 1
        end})
end
return {main = main}
