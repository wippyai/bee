-- MIT. bee node: runs this folder's node without a display until cancelled.
-- Displays reach it over the machine's hive, with bee or bee client from the
-- same folder. A node in no hive takes no display; bee hive init restarts it
-- into the hive.
local io = require("io")
local system = require("system")
local process = require("process")
local channel = require("channel")
local machinename = require("machinename")

local function main(): integer
    local node = system.node.id() or "?"
    local machine = assert(machinename.info())
    local reach = machine.hive and "; open displays with bee in this folder"
        or " in no hive, so no display can attach; run bee hive init and it restarts into the hive"
    io.print("bee node " .. node .. " is running" .. reach .. ", stop with Ctrl+C")
    local lifecycle = assert(process.events())
    while true do
        local selected = channel.select({lifecycle:case_receive()})
        if not selected.ok or selected.value.kind == process.event.CANCEL then return 0 end
    end
end

return {main = main}
