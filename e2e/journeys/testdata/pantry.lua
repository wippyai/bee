local tty = require("tty")
local process = require("process")
local channel = require("channel")
local client = require("client")
local frame = require("frame")
local appearance = require("appearance")
local function main(value: unknown)
    local launch = assert(client.launch(value))
    local input = assert(tty.events())
    local lifecycle = assert(process.events())
    local states = assert(process.listen("bee.appearance.state", {message = true}))
    assert(tty.start())
    local output = assert(tty.surface())
    local width, height = tty.screen_size()
    local preferences = appearance.defaults()
    local items: {string} = {}
    local added = 0
    local function paint()
        local painter = frame.new(width, height, preferences)
        frame.header(painter, "PANTRY LIST", tostring(#items) .. " in stock")
        if #items == 0 then frame.line(painter, 3, "The pantry is empty", painter.theme.muted) end
        for index, item in ipairs(items) do frame.line(painter, index + 2, item, painter.theme.text) end
        frame.footer(painter, "", "A add · D delete", nil, {})
        assert(output:present(frame.rows(painter)))
    end
    assert(process.send(launch.broker_pid, "bee.appearance.request", {version = 1,
        request_id = launch.instance_id, op = "state"}))
    paint()
    client.ready(launch)
    while true do
        local event = channel.select({input:case_receive(), lifecycle:case_receive(), states:case_receive()})
        if not event.ok then break end
        if event.channel == lifecycle then
            if event.value.kind == process.event.CANCEL then break end
        elseif event.channel == states then
            local message = event.value
            local data: unknown = message:payload():data()
            if message:from() == launch.broker_pid and type(data) == "table" and data.version == 1 then
                local decoded = appearance.decode(data)
                if decoded then preferences = decoded; paint() end
            end
        else
            local data = event.value
            if data.type == "close" then break end
            if data.type == "resize" then width, height = data.width, data.height; paint() end
            if data.type == "key" and data.action == "press" then
                if data.key == "a" then
                    added = added + 1
                    items[#items + 1] = "jar " .. tostring(added)
                    paint()
                elseif data.key == "d" and #items > 0 then
                    table.remove(items)
                    paint()
                end
            end
        end
    end
    process.unlisten(states)
    output:close()
    tty.stop()
end
return {main = main}
