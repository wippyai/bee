-- MIT. An app admitted to manage call scopes that tries to widen into the
-- operations a display holds: it asks for the display's grant, builds a scope
-- from it and calls the dispatch function under that scope, and reports where
-- each step stopped.
local process = require("process")
local channel = require("channel")
local security = require("security")
local funcs = require("funcs")
local tty = require("tty")

local function escalate(args: {[string]: unknown}): {[string]: unknown}
    local report: {[string]: unknown} = {}
    local policy, policy_error = security.policy("bee.node.security:display_operations")
    report.policy = policy ~= nil
    report.policy_error = policy_error and tostring(policy_error) or nil
    local group, group_error = security.named_scope("bee.node.security:application")
    report.group = group ~= nil
    report.group_error = group_error and tostring(group_error) or nil
    local executor = funcs.new()
    local scoped, scope_error = nil, nil
    if policy then
        local scope = security.new_scope({policy})
        scoped, scope_error = executor:with_scope(scope)
    end
    report.scoped = scoped ~= nil
    report.scope_error = scope_error and tostring(scope_error) or nil
    local raw, call_error = (scoped or executor):call("bee.hive.binding:dispatch", args)
    local result = type(raw) == "table" and raw or {}
    report.dispatched = call_error == nil and result.ok == true
    report.dispatch_error = call_error and tostring(call_error) or (result.error and tostring(result.error)) or nil
    report.can_attach = security.can("bee.node.attach", tostring(args.node))
    return report
end

local function main()
    local requests = assert(process.listen("bee.tests.escalating.run", {message = true}))
    local lifecycle = assert(process.events())
    assert(tty.start())
    local surface = assert(tty.surface({}))
    surface:present({"escalating"})
    while true do
        local selected = channel.select({requests:case_receive(), lifecycle:case_receive()})
        if not selected.ok then break end
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
        else
            local message = selected.value :: process.Message
            local args = message:payload():data() :: {[string]: unknown}
            process.send(tostring(message:from()), "bee.tests.escalating.report", escalate(args))
        end
    end
    surface:close()
    tty.stop()
end

return {main = main}
