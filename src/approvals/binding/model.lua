-- MIT. Model for the approvals authority.
local sql = require("sql")
local funcs = require("funcs")
local transaction = require("transaction")
local windows = require("windows")
local states = require("states")
local M = {}
M.LABEL = "approval"
M.REQUEST = "bee.approvals.request"
M.DECIDE = "bee.approvals.decide"
M.MANAGE = "bee.approvals.manage"
M.OWN = "bee.approvals.own"
-- A hive peer decides as PEER followed by its node id; the approvals hive
-- service builds that actor for an operation the Hive supervisor forwarded.
M.PEER = "bee.approvals.peer."
function M.hive_peer(actor: string): boolean
    local node = actor:sub(1, #M.PEER) == M.PEER and actor:sub(#M.PEER + 1) or ""
    return node ~= "" and not node:find("[^A-Za-z0-9_.-]")
end
-- Removing a session withdraws its approval requests; the resource is the session ref.
M.FORGET_SESSION = "bee.approvals.forget_session"
M.CONSUME = "bee.approvals.consume"
M.WORKER_NAME = "bee.approvals.outbox"
M.THREAD_GET = "bee.threads.binding:get"
M.THREAD_READ = "bee.threads.binding:read_after"
M.BINDING_PAGES = 4
M.ATTENTION = "bee.attention"
M.DEFAULT_TTL_MS = 600000
M.MAX_PENDING = 32
M.MAX_INBOX = 64
M.MAX_LIST = 64
M.MAX_BATCH = 16
M.MAX_PROPOSAL_BYTES = 8192
M.MAX_SCHEMA_BYTES = 4096
M.EXPIRE_BOUND = 64
M.RETENTION_MS = 604800000
M.REQUEST_KINDS = {"permission", "question"}
M.DECISIONS = {"allow_once", "allow_grant", "deny", "answer", "approved", "denied"}
M.PROPOSAL_KINDS = {"operation", "attempt"}
M.STATES = {"pending", "decided", "expired", "withdrawn", "superseded", "invalidated"}
type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown, replayed: boolean}
type Result = transaction.Result
type Object = {[string]: unknown}
type RequestKind = states.RequestKind
type ApprovalState = states.ApprovalState
type Decision = "approved" | "denied"
type DecisionRecord = {decision_id: string, revision: integer, kind: string, decider: Object, reviewed_revision: integer, reason: string, assurance: Object}
type Row = {contract_version: integer, contract: Object, reviewed_digest: string, effect: Object?, lifecycle_grants: {unknown}, decision_record: DecisionRecord?, window_grant: windows.Grant?, allowed_by_grant: string?, window_max_ttl_ms: integer, reallow: boolean,
    approval_id: string, owner_node: string, workspace_id: string,
    requester_id: string, requester_key: string, request_digest: string, request_kind: RequestKind,
    policy: string, proposal: Object, proposal_digest: string,
    prompt: Object, response_schema: Object,
    thread_id: string?, binding: Object?, revision: integer,
    state: ApprovalState, decision: Decision?, decider_id: string?, decided_at: string?,
    response_json: string?, response: unknown,
    expires_ms: integer, expires_at: string, created_at: string, updated_at: string?,
    effect_completed_at: string?, effect_result: unknown, requesting_session: string?,
}
type ApprovalView = {request_digest: string, contract_version: integer, contract: Object, reviewed_digest: string, effect: Object?, lifecycle_records: Object, window_grant: windows.Grant?, allowed_by_grant: string?, window_max_ttl_ms: integer, reallow: boolean, requesting_session: string?,
    approval_id: string, owner_node: string, workspace_id: string,
    requester_id: string, request_kind: RequestKind, policy: string, proposal: Object,
    proposal_digest: string, prompt: Object, response_schema: Object, thread_id: string?,
    binding: Object?, revision: integer, state: ApprovalState, decision: Decision?, decider_id: string?,
    decided_at: string?, response: unknown,
    effect_completed_at: string?, effect_result: unknown, expires_at: string, created_at: string,
    updated_at: string?,
}
type Operation = (sql.Transaction, string, Object, integer, Object?) -> Result
type Preparation = (funcs.Executor, string, Object, sql.DB) -> (Object?, Result?)
return M
