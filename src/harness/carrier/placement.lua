-- MIT. What a carrier asks placement about the attempt it carries. An attempt
-- is run by the placement it was recorded with; what placement keeps of every
-- attempt is read through its native binding.
local bounds = require("bounds")
local carrier_types = require("carrier_types")
local placement_types = require("placement_types")
local placement_decode = require("placement_decode")
local part_planning = require("part_planning")
local M = {}
type Object = {[string]: unknown}
type IO = carrier_types.IO
type Spec = placement_types.Spec
type Attempt = placement_types.Attempt
local must = part_planning.must
M.RECORDS = "bee.placement.native.binding"
-- ask calls one method of the placement the attempt was recorded with.
local function ask(io: IO, spec: Spec, method: string, request: Object): (unknown, string?)
    local target = spec.placement_binding.methods[method]
    if not target then return nil, "selected placement binds no " .. method end
    request.attempt_id = spec.attempt_id
    local value, err = must(io, target, request)
    return value, err
end
-- spec reads what the attempt runs. The attempt id is all a carrier is given.
function M.spec(io: IO, attempt_id: string): (Spec?, string?)
    local value, err = must(io, M.RECORDS .. ":spec", {attempt_id = attempt_id})
    if err then return nil, err end
    local stored = bounds.object(value)
    if not stored or stored.attempt_id ~= attempt_id then return nil, "the stored spec names another attempt" end
    return stored :: Spec, nil
end
-- outcome reads how an attempt stands and the conversation its agent
-- reported. An attempt that was never recorded has none, which is no error.
function M.outcome(io: IO, attempt_id: string): (placement_decode.Outcome?, string?)
    local value, err, code = must(io, M.RECORDS .. ":outcome", {attempt_id = attempt_id})
    if code == "NOT_FOUND" then return nil, nil end
    if err then return nil, err end
    return placement_decode.outcome(value, attempt_id)
end
function M.start(io: IO, spec: Spec, gateway_binding: string?): (Attempt?, string?)
    local value, err = ask(io, spec, "start", {gateway_binding = gateway_binding})
    if err then return nil, err end
    return placement_decode.attempt(value)
end
function M.status(io: IO, spec: Spec): (Attempt?, string?)
    local value, err = ask(io, spec, "status", {})
    if err then return nil, err end
    local status, invalid = placement_decode.status(value)
    if not status then return nil, invalid end
    return status.attempt, nil
end
-- attach makes this process the recipient of the attempt's output under one
-- generation, the carrier's epoch.
function M.attach(io: IO, spec: Spec, generation: integer): (Attempt?, string?)
    local value, err = ask(io, spec, "attach", {recipient = io.self_pid(), generation = generation})
    if err then return nil, err end
    return placement_decode.attempt(value)
end
function M.stop(io: IO, spec: Spec): (Attempt?, string?)
    local value, err = ask(io, spec, "stop", {mode = "cooperative"})
    if err then return nil, err end
    return placement_decode.attempt(value)
end
function M.reconcile(io: IO, spec: Spec): (Attempt?, string?)
    local value, err = ask(io, spec, "reconcile", {})
    if err then return nil, err end
    return placement_decode.attempt(value)
end
function M.cleanup(io: IO, spec: Spec): (Attempt?, string?)
    local value, err = ask(io, spec, "cleanup", {})
    if err then return nil, err end
    return placement_decode.attempt(value)
end
return M
