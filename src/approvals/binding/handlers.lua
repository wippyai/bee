-- MIT. The host's list of owners whose rows a decision writes. The operation a
-- request names selects its owner here and nowhere else. An owner's handler
-- runs inside the decision's transaction over its own scoped rows: it performs
-- no other effect, and its refusal leaves the request undecided.
local sql = require("sql")
local ended = require("ended")
local grants = require("grants")
local runtime_lease = require("runtime_lease")
local gov_store = require("gov_store")
local gov_approval = require("gov_approval")
local credentials_store = require("credentials_store")
local credentials_admission = require("credentials_admission")
local gateway_store = require("gateway_store")
local gateway_access = require("gateway_access")
local hub_change = require("hub_change")
local hub_changes = require("hub_changes")
local allowances = require("allowances")
local docker_environment = require("docker_environment")
local M = {}
-- worker is the owner's demand worker, woken after the decision commits to
-- perform what the rows now ask for; an owner without one is done with the
-- decision itself.
type Handler = {worker: string?, commit: (sql.Transaction, ended.Ended) -> string?}
local HANDLERS: {[string]: Handler} = {
    ["bee.gov:establish-overlay"] = {worker = "bee.gov.activation_worker", commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return gov_approval.decided(gov_store.approval_rows(tx), request)
    end},
    ["bee.credentials.binding:configuration_setup"] = {commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return credentials_admission.decided(credentials_store.consent_rows(tx), request)
    end},
    ["bee.gateway:access"] = {commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return gateway_access.decided(gateway_store.access_rows(tx), grants.issue(tx, request), request)
    end},
    ["bee.placement.docker.binding:prepare_environment"] = {commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return docker_environment.decided(grants.issue(tx, request), request)
    end},
    ["bee.hub:apply"] = {worker = "bee.gateway.external", commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return hub_change.decided(hub_changes.rows(tx), "installation", request)
    end},
    ["bee.hub:publish"] = {worker = "bee.gateway.external", commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return hub_change.decided(hub_changes.rows(tx), "publication", request)
    end},
    [allowances.INBOUND] = {commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return allowances.decided(grants.issue(tx, request), request)
    end},
    [allowances.OUTBOUND] = {commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return allowances.decided(grants.issue(tx, request), request)
    end},
    [runtime_lease.REF] = {commit = function(tx: sql.Transaction, request: ended.Ended): string?
        return runtime_lease.decided(grants.issue(tx, request), request)
    end},
}
function M.find(operation: unknown): Handler?
    return type(operation) == "string" and HANDLERS[operation] or nil
end
-- origin_closed reports whether the agent connection a request comes from has
-- ended; a request it left in flight is refused.
function M.origin_closed(tx: sql.Transaction, instance: string): (boolean, string?)
    return gateway_store.closed(tx, instance)
end
return M
