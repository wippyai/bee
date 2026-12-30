-- SPDX-License-Identifier: MIT
local tty = require("tty")
local process = require("process")
local channel = require("channel")
local funcs = require("funcs")
local time = require("time")
local cdc = require("cdc")
local view = require("view")
local frame = require("frame")
local appearance = require("appearance")
local client = require("client")
local bounds = require("bounds")
local confirmation = require("confirmation")
local manuals = require("manuals")
type Object = {[string]: unknown}
local EXPIRY_FORMAT = "2006-01-02T15:04:05Z07:00"
local function value(raw: unknown, err: unknown): (Object?, string?)
    local reply = bounds.object(raw)
    if err or not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, fault and bounds.text(fault.message, 4096) or "Client operation is unavailable"
    end
    return bounds.object(reply.value), nil
end
local function main(options: unknown)
    local launch = assert(client.launch(options))
    local input = assert(tty.events())
    local lifecycle = assert(process.events())
    local closes = assert(process.listen("bee.app.close_request", {message = true}))
    local preferences = appearance.chosen(options)
    local changed = assert(cdc.stream("bee:changes", {tables = {"bee_gateway_external_clients", "bee_gateway_bindings"}}))
    local commits = assert(changed:channel())
    -- nil until the list answers.
    local clients: {view.Client}? = nil
    local selected = 1
    local status = ""
    local records: string? = nil
    local guide: string? = nil
    local connecting = false
    local offset = 0
    local menu = frame.menu()
    local changes = assert(process.listen(appearance.TOPIC, {message = true}))
    local function load_guide()
        local content, err = manuals.connect()
        guide = content
        if err then status = err end
    end
    local expiry_due: integer? = nil
    local review = confirmation.new({workspace_id = launch.workspace_id, origin = {app_id = launch.definition_id, instance_id = launch.instance_id, attempt_id = launch.execution_id}})
    local function load()
        local listing, err = value(funcs.call("bee.gateway.binding:external_call", {operation = "list"}))
        if not listing then status = err or "Clients are unavailable"; return end
        local rows = bounds.array(listing.clients, 128)
        if not rows then status = "Client list is invalid"; return end
        local next_clients: {view.Client} = {}
        for _, raw in ipairs(rows) do
            local row = bounds.object(raw)
            local id, name, thread = row and bounds.id(row.client_id), row and bounds.line(row.name, 80), row and bounds.id(row.thread_id)
            local state, expiry = row and bounds.text(row.status, 40), row and bounds.text(row.expires_at, 64)
            if not id or not name or not thread or not state or not expiry then status = "Client list is invalid"; return end
            next_clients[#next_clients + 1] = {client_id = id, name = name, thread_id = thread, status = state, expires_at = expiry}
        end
        clients = next_clients
        selected = math.floor(math.max(1, math.min(selected, #next_clients)))
        expiry_due = nil
        for _, item in ipairs(next_clients) do
            local at = item.status ~= "revoked" and item.status ~= "expired" and time.parse(EXPIRY_FORMAT, item.expires_at) or nil
            if at then
                local ms = math.floor(at:unix_nano() / 1000000)
                if not expiry_due or ms < expiry_due then expiry_due = ms end
            end
        end
    end
    local function count(): integer return clients and #clients or 0 end
    local function act(kind: string, gesture: "enter" | "space" | "click" | "shortcut"?)
        local chosen = clients and clients[selected]
        if kind == "connect" then
            confirmation.cancel(review)
            connecting = true; records = nil; offset = 0
            if not guide then load_guide() end
        elseif kind == "back" then connecting = false; offset = 0
        elseif kind == "revoke" and chosen and chosen.status ~= "revoked" and chosen.status ~= "expired" then
            local target = {client_id = chosen.client_id, thread_id = chosen.thread_id, expires_at = chosen.expires_at, status = chosen.status}
            if not confirmation.active(review) then
                local opened, err = confirmation.open(review, "mcp.revoke", target, "inline", "Revoke " .. chosen.name .. "?", "Revoke " .. chosen.name .. "?")
                status = opened and ("Revoke " .. chosen.name .. "? Enter confirms · Esc keeps access") or err or "Confirmation is unavailable"
                return
            end
            local accepted, err = confirmation.accept(review, target, gesture or "shortcut")
            if not accepted then status = err or "Confirmation failed"; return end
            local revoked, err = value(funcs.call("bee.gateway.binding:external_call", {operation = "revoke", client_id = chosen.client_id}))
            status = revoked and "Access revoked" or err or "Revocation is unavailable"
            load()
        elseif kind == "read" and chosen then
            local page, err = value(funcs.call("bee.gateway.binding:external_call", {operation = "read", client_id = chosen.client_id}))
            if not page then status = err or "Thread is unavailable"; return end
            local rows = bounds.array(page.records, 64) or {}
            local lines: {string} = {}
            for _, raw in ipairs(rows) do
                local row = bounds.object(raw)
                local body = row and bounds.object(row.body)
                local content = body and bounds.object(body.content)
                local text = content and bounds.text(content.text, 16384)
                if text then lines[#lines + 1] = text end
            end
            records = #lines > 0 and table.concat(lines, "\n") or "No tool calls yet"
        elseif kind == "refresh" then load(); if not guide then load_guide() end end
    end
    assert(tty.start())
    local output = assert(tty.surface())
    client.ready(launch)
    load()
    if count() == 0 then load_guide() end
    while true do
        local width, height = tty.screen_size()
        local drawn = view.draw(width, height, preferences, clients, selected, status, records, (connecting or count() == 0) and (guide or "## How to connect\n\nConnection guide is unavailable. R refresh to try again.") or nil, offset)
        offset = drawn.offset
        frame.render(drawn, menu, preferences)
        assert(output:present(drawn.rows, {width = width, height = height, cursor = {x = 1, y = 1, visible = false}}))
        local cases = {input:case_receive(), lifecycle:case_receive(), closes:case_receive(), commits:case_receive(), changes:case_receive()}
        local expiry: time.Timer? = nil
        if expiry_due then
            expiry = assert(time.timer(tostring(math.max(1, expiry_due - math.floor(time.now():unix_nano() / 1000000))) .. "ms"))
            cases[#cases + 1] = expiry:channel():case_receive()
        end
        local event = channel.select(cases)
        if expiry then expiry:stop() end
        if not event.ok then break end
        if event.channel == lifecycle then
            if event.value.kind == process.event.CANCEL then break end
        elseif event.channel == closes then
            local message = event.value
            local closing = client.close_request(launch, tostring(message:from()), message:payload():data())
            if closing then client.close_reply(launch, closing.request_id, {action = "accept"}); break end
        elseif event.channel == changes then preferences = appearance.chosen(event.value:payload():data())
        elseif event.channel == commits or (expiry and event.channel == expiry:channel()) then load()
        else
            local data = frame.route(menu, event.value, false)
            local reading = not records and (connecting or count() == 0)
            local function scroll(amount: integer)
                offset = math.floor(math.max(0, math.min(math.max(0, drawn.total - drawn.capacity), offset + amount)))
            end
            if type(data) == "table" and data.type == "key" and data.action == "press" then
                if data.key_type == "esc" or data.key_type == "escape" then
                    if confirmation.active(review) then confirmation.cancel(review); status = "" elseif records then records = nil elseif connecting and count() > 0 then connecting = false; offset = 0 else break end
                elseif data.key_type == "up" and reading then scroll(-1)
                elseif data.key_type == "down" and reading then scroll(1)
                elseif data.key_type == "pgup" and reading then scroll(-drawn.capacity)
                elseif data.key_type == "pgdown" and reading then scroll(drawn.capacity)
                elseif data.key_type == "up" then selected = math.floor(math.max(1, selected - 1)); confirmation.cancel(review)
                elseif data.key_type == "down" then selected = math.floor(math.min(count(), selected + 1)); confirmation.cancel(review)
                elseif data.key_type == "enter" then act(confirmation.active(review) and "revoke" or (reading and "refresh" or "read"), "enter")
                elseif type(data.key) == "string" and data.key:lower() == "h" then act("connect")
                elseif type(data.key) == "string" and data.key:lower() == "x" and not reading then act("revoke")
                elseif type(data.key) == "string" and data.key:lower() == "r" then act("refresh") end
            elseif type(data) == "table" and data.type == "mouse" and data.action == "wheel" and reading then
                scroll((data.button == "wheel_up" or data.button == "up") and -1 or 1)
            elseif type(data) == "table" and data.type == "mouse" and data.action == "press" and data.button == "left" then
                local hit = frame.hit(drawn.hits, math.floor(tonumber(data.x) or 0), math.floor(tonumber(data.y) or 0))
                if hit then if hit.kind == "client" then selected = hit.index; confirmation.cancel(review) else act(hit.kind, "click") end end
            end
        end
    end
    confirmation.cancel(review)
    changed:close()
    process.unlisten(changes)
    output:close()
    tty.stop()
end
return {main = main}
