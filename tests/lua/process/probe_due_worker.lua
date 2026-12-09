-- MIT. A worker that names one future instant at which work is due, then
-- none; it reports each pass to the process that started it.
local process = require("process")
local worker = require("worker")
local function main(parent: string, unsettled: boolean?)
    local passes = 0
    local named = false
    worker.run({name = unsettled and "bee.test.probe_unsettled_worker" or "bee.test.probe_due_worker", wake = "bee.test.probe_wake",
        due = function(): integer?
            if named then return nil end
            named = true
            return unsettled and 0 or 3600000
        end,
        pass = function(): boolean
            passes = passes + 1
            if parent ~= "" then process.send(parent, "bee.test.probe_pass", passes) end
            return true
        end})
    if parent ~= "" then process.send(parent, "bee.test.probe_done", passes) end
end
return {main = main}
