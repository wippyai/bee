-- MIT. A worker following one table's commits; its second pass is held until
-- the suite releases it, while commits pile up behind it.
local process = require("process")
local worker = require("worker")
local function main(suite: string)
    local release = assert(process.listen("bee.test.probe_changes.release", {message = true}))
    local passes = 0
    worker.run({name = "bee.test.probe_changes", changes = {"bee_test_probe_changes"}, pass = function(): boolean
        passes = passes + 1
        process.send(suite, "bee.test.probe_changes.pass", passes)
        if passes == 2 then assert((release:receive())) end
        return true
    end})
end
return {main = main}
