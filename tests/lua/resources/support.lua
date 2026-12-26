-- MIT. Folder names and folder grants for cases, as the host and the person
-- would make them.
local bounds = require("bounds")
local folders = require("folders")
local store = require("store")
local grants = require("grants")
local clock = require("clock")
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
local function fail(code: string?, message: string?): Reply return {ok = false, value = nil, error = {code = code or "INTERNAL", message = message or "refused"}} end
local function associate(value: unknown): Reply
    local asked = assert(bounds.object(value))
    local access: folders.Access = asked.allowed_access == "write" and "write" or "read"
    local db = assert(store.open())
    local code, refused = folders.define(db, {workspace_id = tostring(asked.workspace_id), name = tostring(asked.name), root_ref = tostring(asked.root_ref),
        subpath = asked.subpath == nil and "" or tostring(asked.subpath), access = access})
    db:release()
    if code then return fail(code, refused) end
    return {ok = true, value = asked}
end
local function list(value: unknown): Reply
    local db = assert(store.open())
    local names, problem = folders.names(db, tostring(assert(bounds.object(value)).workspace_id))
    db:release()
    if not names then return fail("STORAGE", problem) end
    local found: {{[string]: unknown}} = {}
    for index, item in ipairs(names) do found[index] = {name = item.name, root_ref = item.root_ref, subpath = item.subpath, allowed_access = item.access} end
    return {ok = true, value = {associations = found}}
end
-- revoke ends one grant and nothing more, as a node that stops right after
-- the person's decision leaves it.
local function revoke(value: unknown): Reply
    local id = tostring(assert(bounds.object(value)).grant_id)
    local db = assert(store.open())
    local tx = assert(db:begin())
    local grant = grants.read(tx, id)
    local problem = grant and grants.revoke(tx, grant, grant.revision, "bee.test.person", clock.milliseconds()) or (not grant and "grant is missing" or nil)
    if problem then tx:rollback() else assert(tx:commit()) end
    db:release()
    if problem then return fail("CONFLICT", problem) end
    return {ok = true, value = {grant_id = id}}
end
-- expire lets the time of one grant pass, as the approval owner's pass does.
local function expire(value: unknown): Reply
    local id = tostring(assert(bounds.object(value)).grant_id)
    local db = assert(store.open())
    local tx = assert(db:begin())
    assert(tx:execute("UPDATE bee_approval_grants SET until_ms = 1 WHERE grant_id = ?", {id}))
    for _, grant in ipairs(assert(grants.due(tx, clock.milliseconds(), 1024))) do
        if grant.grant_id == id then assert(not grants.expire(tx, grant, clock.milliseconds())) end
    end
    assert(tx:commit())
    db:release()
    return {ok = true, value = {grant_id = id}}
end
return {associate = associate, list = list, revoke = revoke, expire = expire}
