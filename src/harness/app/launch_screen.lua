-- MIT. What a window shows until its agent draws there: one screen at a time,
-- which the person can always leave.
local tty = require("tty")
local process = require("process")
local channel = require("channel")
local client = require("client")
local appearance = require("appearance")
local frame_ui = require("frame")
local restore_view = require("restore_view")
local M = {}
type Draw = (integer, integer, appearance.Preferences) -> frame_ui.View
-- take reads one value of a channel the screen also waits on; an answer other
-- than nil ends the screen with it.
type Wait = {channel: channel.Channel<unknown>, take: (unknown) -> string?}
type Screen = {launch: client.Launch, input: tty.EventChannel, lifecycle: channel.Channel<process.Event>, closes: channel.Channel<process.Message>,
    preferences: appearance.Preferences, ready: boolean}
function M.new(launch: client.Launch, input: tty.EventChannel, lifecycle: channel.Channel<process.Event>, closes: channel.Channel<process.Message>): Screen
    return {launch = launch, input = input, lifecycle = lifecycle, closes = closes, preferences = launch.appearance, ready = false}
end
-- say tells the broker once that the window shows something. Everything that
-- takes long happens behind a screen, never before it.
local function say(screen: Screen)
    if not screen.ready then client.ready(screen.launch, {negotiate_close = true}) end
    screen.ready = true
end
function M.paint(screen: Screen, status: string, heading: string)
    local output = assert(tty.surface())
    local width, height = tty.screen_size()
    local frame = restore_view.draw(width, height, screen.preferences, status, heading, "")
    assert(output:present(frame.rows, {cursor = {x = 1, y = 1, visible = false}}))
    say(screen)
    assert(output:close())
end
-- hold shows a screen until a wait or a key ends it, and answers with what
-- did: "closed" when the person or the window's owner ended the window.
function M.hold(screen: Screen, draw: Draw, waits: {Wait}, press: ((string) -> string?)?): string
    local output = assert(tty.surface())
    local width, height = tty.screen_size()
    local states = assert(process.listen(appearance.TOPIC, {message = true}))
    local menu = frame_ui.menu()
    local dirty = true
    local ended: string? = nil
    local function key(data: tty.TTYEvent): string?
        if data.key_type == "escape" or data.key_type == "esc" or (data.ctrl and data.key == "q") then return "closed" end
        dirty = true
        return press and press((data.key_type == "return" or data.key_type == "enter") and "enter" or tostring(data.key):lower())
    end
    while not ended do
        if dirty then
            local frame = draw(width, height, screen.preferences)
            frame_ui.render(frame, menu, screen.preferences)
            assert(output:present(frame.rows, {cursor = {x = 1, y = 1, visible = false}}))
            dirty = false
            say(screen)
        end
        local cases = {screen.input:case_receive(), screen.lifecycle:case_receive(), screen.closes:case_receive(), states:case_receive()}
        for _, wait in ipairs(waits) do if wait.channel ~= screen.lifecycle then cases[#cases + 1] = wait.channel:case_receive() end end
        local event = channel.select(cases)
        if not event.ok then ended = "closed"
        elseif event.channel == screen.lifecycle then
            if event.value.kind == process.event.CANCEL then ended = "closed" end
        elseif event.channel == screen.closes then
            local close = client.close_request(screen.launch, tostring(event.value:from()), event.value:payload():data())
            if close then
                client.close_reply(screen.launch, close.request_id, {action = "accept"})
                ended = "closed"
            end
        elseif event.channel == states then
            local payload: unknown = event.value:payload():data()
            local decoded = tostring(event.value:from()) == screen.launch.broker_pid and type(payload) == "table" and appearance.decode(payload.appearance) or nil
            if decoded then screen.preferences, dirty = decoded, true end
        elseif event.channel == screen.input then
            local raw = frame_ui.decode(event.value)
            local data, handled = nil, false
            if raw then data, handled = frame_ui.route(menu, raw) end
            dirty = dirty or handled
            if data and data.type == "close" then ended = "closed"
            elseif data and (data.type == "resize" or data.type == "start") then width, height, dirty = data.width, data.height, true
            elseif data and data.type == "key" and data.action == "press" then ended = key(data) end
        end
        for _, wait in ipairs(waits) do
            if not ended and event.ok and event.channel == wait.channel then ended, dirty = wait.take(event.value), true end
        end
    end
    process.unlisten(states)
    output:close()
    return ended or "closed"
end
return M
