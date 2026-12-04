-- MIT. Runs one preparer cleanup in its own process and reports the outcome.
local process = require("process")
local workdir_preparers = require("workdir_preparers")
local types = require("types")
return {main = function(attempt: types.Attempt, reporter: string, hold: boolean?)
    local lifecycle = hold and assert(process.events()) or nil
    local ok, err = workdir_preparers.cleanup(attempt)
    process.send(reporter, "bee.test.cleanup.result", {ok = ok, err = err})
    if lifecycle then
        while true do
            local event = lifecycle:receive()
            if not event or event.kind == process.event.CANCEL then return end
        end
    end
end}
