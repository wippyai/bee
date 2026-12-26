-- MIT. Records an attempt on an admitted action as a start does, for cases
-- that need one without an agent: its row, and what its thread keeps of it.
local sql = require("sql")
local bounds = require("bounds")
local decoders = require("decoders")
local record = require("record")
local boundary = require("boundary")
local reader = require("reader")
local transaction = require("transaction")
local lifecycle = require("lifecycle")
local attempts = require("attempts")
local placement_types = require("placement_types")
local service_types = require("service_types")
local DIGEST = string.rep("a", 64)
local function handle(request: unknown): service_types.Reply
    return boundary.run(function(db: sql.DB, actor: string, raw: unknown): transaction.Result
        local input = assert(bounds.object(raw))
        local thread_id, action_id, attempt_id = assert(bounds.id(input.thread_id)), assert(bounds.id(input.action_id)), assert(bounds.id(input.attempt_id))
        local key = assert(bounds.id(input.idempotency_key))
        local prepared = assert(decoders.prepared(input.prepared))
        return transaction.write(db, function(tx: sql.Transaction): transaction.Result
            if attempts.by_key(tx, actor, key) then return transaction.success({attempt_id = attempt_id}, true) end
            local action = reader.action(tx, thread_id, action_id)
            local stored = action and reader.record(tx, thread_id, action.admitted_record_id)
            local admission = stored and record.decode_json(stored.record_json)
            if not admission or admission.kind ~= "action.admitted" then return transaction.failure("NOT_FOUND", "action does not exist") end
            admission.body.principal_id = bounds.id(input.principal_id) or admission.body.principal_id
            local committed, refused = lifecycle.enter(tx, actor, {thread_id = thread_id, action_id = action_id, attempt_id = attempt_id,
                previous = bounds.id(input.expected_previous_attempt_id), admitted = admission.body, prepared = prepared})
            if not committed then return refused or transaction.failure("INTERNAL", "the thread did not record the attempt") end
            local fields: unknown = {owner_id = actor, owner_incarnation = 1, required_cleanup = "direct_process", required_exit_observation = "independent", resources = {}, secrets = {}, thread_id = thread_id, action_id = action_id, attempt_id = attempt_id, idempotency_key = key,
                binding_ref = prepared.binding_ref, launch = {}, delivery = {arguments = {}, files = {}}}
            local intended = attempts.intend(tx, fields :: placement_types.Spec, DIGEST, {kind = "native", capability = "direct_process", exit_observation = "independent"}, committed.record_id)
            if not intended.ok then return transaction.failure(intended.code or "INTERNAL", intended.message or "the attempt was not recorded") end
            return transaction.success({record_id = committed.record_id, sequence = committed.sequence, attempt_id = attempt_id}, false)
        end)
    end, request)
end
return {handle = handle}
