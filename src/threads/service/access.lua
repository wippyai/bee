-- MIT. Who the caller is and what a role or host grant permits. Membership
-- rows are read by the operations inside their transaction; this facade
-- only interprets them and the caller's security context.
local security = require("security")
local bounds = require("bounds")
local M = {}
M.CREATE = "bee.threads.create"
M.OBSERVE = "bee.threads.observe"
M.LIFECYCLE = "bee.threads.lifecycle"
M.CARRIER = "bee.threads.carrier"
M.APP_ALIAS = "bee.threads.app_alias"
M.WORKSPACE = "bee.threads.workspace"
M.SESSIONS_OWNER = "bee.threads.sessions_owner"
-- The authenticated actor; a payload never selects it.
function M.actor(): string?
    local actor = security.actor()
    if not actor then return nil end
    return bounds.id(actor:id())
end
-- The workspace the caller's host-issued identity is bound to: application
-- principals carry it from the broker, gateway subjects from their binding.
-- A request never names it.
function M.workspace(): string?
    local actor = security.actor()
    if not actor then return nil end
    return bounds.id(actor:meta().workspace_id)
end
function M.may_list_workspace(workspace_id: string): boolean
    return security.can(M.WORKSPACE, workspace_id)
end
-- Forwarded principals act under an id only the hive admission derives:
-- actor creation is policed, so no local identity may mint it, and every
-- forwarded path keeps its database-anchored checks. This mirrors the
-- hive principal encoding and must change with it.
M.FORWARDED_PREFIX = "bee.hive.member."
function M.forwarded(actor: string?): boolean
    if type(actor) ~= "string" then return false end
    return (actor):sub(1, #M.FORWARDED_PREFIX) == M.FORWARDED_PREFIX
end
function M.may_create(thread_id: string): boolean
    return security.can(M.CREATE, thread_id)
end
function M.may_observe(thread_id: string): boolean
    return security.can(M.OBSERVE, thread_id)
end
function M.may_direct_lifecycle(thread_id: string): boolean
    return security.can(M.LIFECYCLE, thread_id)
end
function M.may_carry(thread_id: string): boolean
    return security.can(M.CARRIER, thread_id)
end
-- A Principal is who a Sessions operation acts for: the authenticated actor
-- and the workspace its host-issued identity is bound to. The entry of the
-- operation verifies it once and passes it on as this value. Every caller acts
-- from a workspace, the node's own services from the one they act for; the
-- second result is why there is no principal.
type Principal = {id: string, workspace: string}
function M.sessions_principal(): (Principal?, string?)
    if not security.can(M.SESSIONS_OWNER, "*") then return nil, "only the Sessions owner may use the session store" end
    local id, workspace = M.actor(), M.workspace()
    if not id or not workspace then return nil, "the authenticated caller has no workspace" end
    return {id = id, workspace = workspace}, nil
end
local function home_of(address: string): string?
    return address:match("^[a-z]+:[^:]+:([^:]+):[^:]+$")
end
-- visible is the workspace a principal reads the address in: its own, or the
-- address's when a host grant lets it list that one.
function M.visible(who: Principal, address: string): string
    local target = home_of(address)
    if target and target ~= who.workspace and M.may_list_workspace(target) then return target end
    return who.workspace
end
-- reach is the workspace a principal may change the address in, or nil when
-- changing another workspace's session needs a host grant it lacks.
function M.reach(who: Principal, address: string, operation: string): string?
    local target = home_of(address)
    if not target or target == who.workspace then return who.workspace end
    return security.can("bee.sessions.workspace." .. operation, target) and target or nil
end
-- The application broker backfills retained instances, attests current opens
-- and fences a family's threads after admission loss.
function M.may_alias(stable: string): boolean
    return security.can(M.APP_ALIAS, stable)
end
function M.submits(role: string): boolean
    return role == "owner" or role == "participant"
end
function M.administers(role: string): boolean
    return role == "owner"
end
return M
