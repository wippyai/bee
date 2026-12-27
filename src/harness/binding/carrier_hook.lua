-- SPDX-License-Identifier: MIT
-- A hook its agent waits on, put to the carrier of the attempt. The carrier
-- answers once: with what the hook is to say, or why it cannot say it.
local bounds = require("bounds")
local funcs = require("funcs")
local security = require("security")
local process = require("process")
local channel = require("channel")
local time = require("time")
local uuid = require("uuid")
local transport = require("transport")
local supervisor = require("supervisor")
type Object = {[string]: unknown}
type Reply = {ok: boolean, value?: Object, error?: {code: string, message: string}}
-- Hook is what tells one kind of hook from the other: the right its caller
-- holds, the carrier's topics, how a refusal is named and how long it waits.
type Hook = {kind: string, right: string, topic: string, reply: string, refused: string, wait: string}
local PERMISSION: Hook = {kind = "permission", right = "bee.harness.permission_hook", topic = "bee.carrier.permission.hook", reply = "bee.carrier.permission.reply/",
    refused = "PERMISSION_REFUSED", wait = "600s"}
local EXTENSION: Hook = {kind = "extension", right = "bee.harness.extension_hook", topic = "bee.carrier.extension.hook", reply = "bee.carrier.extension.reply/",
    refused = "HOOK_BOUNDARY", wait = tostring(supervisor.budget("unknown", "tool.before").chain_ms) .. "ms"}
local function ask(hook: Hook, raw: unknown): Reply
    local kind = hook.kind
    local function fail(message: string): Reply return {ok = false, error = {code = hook.refused, message = message}} end
    local input = bounds.object(raw)
    local binding_id, event_id = input and bounds.id(input.binding_id), input and bounds.id(input.event_id)
    local payload = input and bounds.object(input.payload)
    local actor = security.actor()
    local subject = actor and bounds.id(actor:id())
    if not input or not binding_id or not event_id or not payload or not subject or not security.can(hook.right, subject)
        or bounds.fields(input, {"binding_id", "event_id", "payload"}) then return fail(kind .. " hook is not authenticated") end
    local checked, check_error = funcs.call("bee.gateway.binding:check", {binding_id = binding_id})
    local reply = bounds.object(checked)
    local binding = reply and reply.ok == true and bounds.object(reply.value) or nil
    local attempt = binding and bounds.id(binding.attempt_id)
    if check_error or not binding or not attempt or binding.valid ~= true or binding.subject ~= subject then return fail(kind .. " hook binding changed") end
    local pid = process.registry.lookup(transport.CARRIER .. attempt)
    if not pid or not process.monitor(pid) then return fail(kind .. " hook carrier is unavailable") end
    local events = assert(process.events())
    local topic = hook.reply .. assert(uuid.v4())
    local responses = assert(process.listen(topic, {message = true}))
    local deadline = time.after(hook.wait)
    process.send(tostring(pid), hook.topic, {reply_topic = topic, binding_id = binding_id,
        event_id = event_id, payload = payload, subject = subject, attempt_id = attempt, epoch = binding.carrier_epoch})
    local result: Reply? = nil
    while not result do
        local selected = channel.select({responses:case_receive(), deadline:case_receive(), events:case_receive()})
        if not selected.ok or selected.channel == deadline then result = fail(kind .. " hook was not answered in time")
        elseif selected.channel == events then
            local event = selected.value
            if event.kind == process.event.CANCEL or (event.kind == process.event.EXIT and tostring(event.from) == tostring(pid)) then
                result = fail(kind .. " hook carrier ended before it answered")
            end
        elseif tostring(selected.value:from()) == tostring(pid) then
            local answer = bounds.object(selected.value:payload():data())
            local value = answer and answer.ok == true and bounds.object(answer.value)
            if value then result = {ok = true, value = value}
            else result = fail(answer and bounds.text(answer.error, 4096) or kind .. " hook carrier refused") end
        end
    end
    process.unlisten(responses)
    process.unmonitor(pid)
    return result
end
return {
    permission = function(raw: unknown): Reply return ask(PERMISSION, raw) end,
    extension = function(raw: unknown): Reply return ask(EXTENSION, raw) end,
}
