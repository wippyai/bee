-- MIT. A worker that names one future instant at which work is due, then
-- none; it reports each pass to the process that started it.
local process = require("process")
local time = require("time")
local worker = require("worker")
local function main(parent: string)
    local passes = 0
    local named = false
    worker.run({name = "bee.test.probe_due_worker", wake = "bee.test.probe_wake",
        due = function(): integer?
            if named then return nil end
            named = true
            return math.floor(time.now():unix_nano() / 1000000) + 3600000
        end,
        pass = function(): boolean
            passes = passes + 1
            process.send(parent, "bee.test.probe_pass", passes)
            return true
        end})
    process.send(parent, "bee.test.probe_done", passes)
end
return {main = main}
