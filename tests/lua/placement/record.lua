-- MIT. Records the attempt of a case's spec under its caller, as the start
-- entry does: its key is looked up before anything that can change is read.
local bounds = require("bounds")
local types = require("types")
local spec_codec = require("spec")
local native = require("native")
local docker = require("docker")
local store = require("store")
local arrange = require("arrange")
local function handle(value: unknown): native.Reply
    local asked = assert(bounds.object(value))
    local spec = assert(bounds.object(asked.spec)) :: types.Spec
    local digest = assert(spec_codec.digest(spec))
    spec_codec.name(spec)
    local db = assert(store.open())
    local row = store.by_key(db, spec.owner_id, spec.idempotency_key)
    local attempt = row and row.request_digest == digest and store.attempt(db, tostring(row.attempt_id)) or nil
    if not attempt then
        local tx = assert(db:begin())
        arrange.thread(tx, spec)
        assert(tx:commit())
    end
    db:release()
    if attempt then return {ok = true, error = nil, value = attempt} end
    if spec.placement_binding.placement_kind == "docker" then return docker.record(spec, digest) end
    return native.record(spec, digest, nil, bounds.line(asked.starter, 512))
end
return {handle = handle}
