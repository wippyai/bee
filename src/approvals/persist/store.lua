-- MIT. SQL access for approval requests and their ordered changes.
local sql = require("sql")
local json = require("json")
local bounds = require("bounds")
local windows = require("windows")
local grants = require("grants")
local M = {}
type NewRequest = {
    approval_id: string, owner_node: string, workspace_id: string,
    requester_id: string, requester_key: string, request_digest: string, request_kind: string,
    policy: string, proposal_json: string, proposal_digest: string, prompt_json: string,
    response_schema_json: string, thread_id: string?, binding_json: string?, expires_ms: integer,
    expires_at: string, created_at: string, contract_version: integer, contract_json: string,
    reviewed_digest: string, requesting_session: string?,
}

local function query(tx: sql.Transaction, statement: string, params: {unknown}): ({unknown}?, string?)
    local rows, err = tx:query(statement, params)
    if err or not rows then return nil, "approval store query failed: " .. tostring(err) end
    return rows, nil
end

local function execute(tx: sql.Transaction, statement: string, params: {unknown}, detail: string): string?
    local _, err = tx:execute(statement, params)
    if err then return detail .. ": " .. tostring(err) end
    return nil
end

function M.request(tx: sql.Transaction, approval_id: string): (unknown?, string?)
    local found, err = query(tx, "SELECT * FROM bee_approval_requests WHERE approval_id = ?", {approval_id})
    if err then return nil, err end
    if not found or #found == 0 then return nil, nil end
    return found[1], nil
end

function M.request_by_key(tx: sql.Transaction, requester_id: string, requester_key: string): ({unknown}?, string?)
    return query(tx, "SELECT * FROM bee_approval_requests WHERE requester_id = ? AND requester_key = ?", {requester_id, requester_key})
end

function M.pending_count(tx: sql.Transaction, requester_id: string): (unknown?, string?)
    local found, err = query(tx, "SELECT COUNT(*) AS count FROM bee_approval_requests WHERE requester_id = ? AND state = 'pending'", {requester_id})
    if err then return nil, err end
    local values = found and bounds.object(found[1]) or nil
    if not values then return nil, nil end
    return values.count, nil
end

-- NEXT orders one change of a request after every change recorded before it.
local NEXT = "(SELECT COALESCE(MAX(seq), 0) + 1 FROM bee_approval_requests)"
function M.insert_request(tx: sql.Transaction, value: NewRequest): string?
    return execute(tx, "INSERT INTO bee_approval_requests (approval_id, owner_node, workspace_id, requester_id, requester_key, request_digest, request_kind, policy, proposal_json, proposal_digest, prompt_json, response_schema_json, thread_id, binding_json, revision, state, expires_ms, expires_at, created_at, updated_at, contract_version, contract_json, reviewed_digest, requesting_session, seq) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 'pending', ?, ?, ?, ?, ?, ?, ?, ?, " .. NEXT .. ")",
        {value.approval_id, value.owner_node, value.workspace_id, value.requester_id, value.requester_key,
            value.request_digest, value.request_kind, value.policy, value.proposal_json, value.proposal_digest, value.prompt_json,
            value.response_schema_json, value.thread_id or sql.NULL, value.binding_json or sql.NULL, value.expires_ms, value.expires_at,
            value.created_at, value.created_at, value.contract_version, value.contract_json, value.reviewed_digest,
            value.requesting_session or sql.NULL}, "record approval request")
end

-- transition ends one pending request at its next revision, once: of two
-- decisions racing for it, the later finds nothing pending. notice leaves the
-- outcome owed to the asking session.
function M.transition(tx: sql.Transaction, approval_id: string, revision: integer, state: string, decision: string?,
    decider_id: string?, decided_at: string?, response_json: string?, decision_json: string?, updated_at: string, notice: boolean): string?
    local result, err = tx:execute("UPDATE bee_approval_requests SET revision = ?, state = ?, decision = ?, decider_id = ?, decided_at = ?, response_json = ?, decision_json = ?, updated_at = ?, notice_revision = ?, seq = " .. NEXT .. " WHERE approval_id = ? AND state = 'pending' AND revision = ?",
        {revision, state, decision or sql.NULL, decider_id or sql.NULL, decided_at or sql.NULL, response_json or sql.NULL, decision_json or sql.NULL,
            updated_at, notice and revision or sql.NULL, approval_id, revision - 1})
    if err or not result then return "settle approval request: " .. tostring(err) end
    return result.rows_affected ~= 1 and "CONFLICT: the request was already decided" or nil
end

-- complete records what became of a decided request's work, once: the same
-- outcome told again changes nothing, another one conflicts, and a request
-- retention already forgot takes none.
function M.complete(tx: sql.Transaction, approval_id: string, state: string, result_json: string, at: string): string?
    local result, err = tx:execute("UPDATE bee_approval_requests SET revision = revision + 1, effect_state = ?, effect_completed_at = ?, effect_result_json = ?, updated_at = ?, notice_revision = CASE WHEN requesting_session IS NULL THEN NULL ELSE revision + 1 END, seq = " .. NEXT .. " WHERE approval_id = ? AND state = 'decided' AND effect_state IS NULL",
        {state, at, result_json, at, approval_id})
    if err or not result then return "record approval outcome: " .. tostring(err) end
    if result.rows_affected == 1 then return nil end
    local found, read_error = query(tx, "SELECT effect_state, effect_result_json FROM bee_approval_requests WHERE approval_id = ?", {approval_id})
    local row = found and bounds.object(found[1])
    if read_error or not row then return read_error end
    return (row.effect_state ~= state or row.effect_result_json ~= result_json) and "CONFLICT: the request already records another outcome" or nil
end
-- notices lists the outcomes asking sessions have yet to hear, after one change.
function M.notices(db: sql.DB, after: integer, limit: integer): ({unknown}?, string?)
    local rows, err = db:query("SELECT seq, approval_id, notice_revision, workspace_id, requesting_session, state, decision, prompt_json, response_json, effect_state, effect_result_json FROM bee_approval_requests WHERE notice_revision IS NOT NULL AND seq > ? ORDER BY seq LIMIT ?", {after, limit})
    if not rows or err then return nil, "read approval notices: " .. tostring(err) end
    return rows, nil
end
function M.noticed(db: sql.DB, approval_id: string, revision: integer): string?
    local _, err = db:execute("UPDATE bee_approval_requests SET notice_revision = NULL WHERE approval_id = ? AND notice_revision = ?", {approval_id, revision})
    return err and "settle approval notice: " .. tostring(err) or nil
end

-- unannounced lists the requests changed since this node was last told of
-- them; announced marks one told up to a change.
function M.unannounced(tx: sql.Transaction, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT * FROM bee_approval_requests WHERE announced_seq < seq ORDER BY seq LIMIT ?", {limit})
end
function M.announced(db: sql.DB, approval_id: string, seq: integer): string?
    local _, err = db:execute("UPDATE bee_approval_requests SET announced_seq = ? WHERE approval_id = ?", {seq, approval_id})
    return err and "settle approval announcement: " .. tostring(err) or nil
end
-- head is the last change recorded. Retention keeps the request that holds
-- it, so a cursor never runs ahead of the head.
function M.head(tx: sql.Transaction): (integer?, string?)
    local found, err = query(tx, "SELECT COALESCE(MAX(seq), 0) AS seq FROM bee_approval_requests", {})
    local row = found and bounds.object(found[1])
    local seq = row and bounds.count(row.seq)
    if err or not seq then return nil, err or "approval change order is corrupt" end
    return seq, nil
end
-- changed_after lists each request changed after one position once, in the
-- order of its last change.
function M.changed_after(tx: sql.Transaction, after: integer, limit: integer, workspace_id: string?): ({unknown}?, string?)
    return query(tx, "SELECT * FROM bee_approval_requests WHERE seq > ? AND (? IS NULL OR workspace_id = ?) ORDER BY seq LIMIT ?",
        {after, workspace_id or sql.NULL, workspace_id or sql.NULL, limit})
end

function M.snapshot(tx: sql.Transaction, owner_node: string, workspace_id: string, after_key: string, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT * FROM bee_approval_requests WHERE owner_node = ? AND workspace_id = ? AND approval_id > ? ORDER BY approval_id LIMIT ?",
        {owner_node, workspace_id, after_key, limit})
end

type ListFilter = {
    policy: string?,
    ref: string?,
    states: {string}?,
    decision: string?,
    active_window: boolean?,
    live_pending: boolean?,
    payload_match: {{key: string, value: string}}?,
    now: integer?,
}

function M.list(tx: sql.Transaction, requester_id: string, workspace_id: string?, limit: integer, filter: ListFilter?): ({unknown}?, string?)
    local clauses: {string} = {"r.requester_id = ?"}
    local params: {unknown} = {requester_id}
    if workspace_id then
        clauses[#clauses + 1] = "r.workspace_id = ?"
        params[#params + 1] = workspace_id
    end
    if filter then
        if filter.policy then
            clauses[#clauses + 1] = "r.policy = ?"
            params[#params + 1] = filter.policy
        end
        if filter.ref then
            clauses[#clauses + 1] = "json_extract(r.proposal_json, '$.ref') = ?"
            params[#params + 1] = filter.ref
        end
        if filter.states and #filter.states > 0 then
            local marks: {string} = {}
            for _, state in ipairs(filter.states) do
                marks[#marks + 1] = "?"
                params[#params + 1] = state
            end
            clauses[#clauses + 1] = "r.state IN (" .. table.concat(marks, ",") .. ")"
        end
        if filter.decision then
            clauses[#clauses + 1] = "r.decision = ?"
            params[#params + 1] = filter.decision
        end
        if filter.live_pending and filter.now then
            clauses[#clauses + 1] = "r.state = 'pending' AND r.expires_ms > ?"
            params[#params + 1] = filter.now
        end
        if filter.active_window and filter.now then
            clauses[#clauses + 1] = "r.state = 'decided' AND r.decision = 'approved'"
                .. " AND EXISTS (SELECT 1 FROM bee_approval_grants g WHERE g.grant_id = r.window_grant_id"
                .. " AND g.owner_node = r.owner_node AND g.workspace_id = r.workspace_id"
                .. " AND g.requester_id = r.requester_id AND g.domain = 'approval_window'"
                .. " AND g.state = 'active' AND g.revoked_at IS NULL AND g.until_ms > ?)"
            params[#params + 1] = filter.now
        end
        if filter.payload_match then
            for _, pair in ipairs(filter.payload_match) do
                clauses[#clauses + 1] = "json_extract(r.proposal_json, ?) = ?"
                params[#params + 1] = "$.payload." .. pair.key
                params[#params + 1] = pair.value
            end
        end
    end
    params[#params + 1] = limit
    return query(tx, "SELECT r.* FROM bee_approval_requests r WHERE " .. table.concat(clauses, " AND ")
        .. " ORDER BY r.created_at DESC, r.approval_id DESC LIMIT ?", params)
end

-- pending_of lists the pending requests one connection asked, or that ask for
-- a session or name it as their subject.
function M.pending_of(tx: sql.Transaction, requester: string, instance: string?, limit: integer): ({unknown}?, string?)
    if instance then
        return query(tx, "SELECT * FROM bee_approval_requests WHERE requester_id = ? AND state = 'pending' AND json_extract(contract_json, '$.origin.instance_id') = ? ORDER BY seq LIMIT ?", {requester, instance, limit})
    end
    return query(tx, "SELECT * FROM bee_approval_requests WHERE state = 'pending' AND (requester_id = ? OR json_extract(proposal_json, '$.payload.subject') = ?) ORDER BY seq LIMIT ?", {requester, requester, limit})
end
function M.due(tx: sql.Transaction, now: integer, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT * FROM bee_approval_requests WHERE state = 'pending' AND expires_ms <= ? ORDER BY expires_ms LIMIT ?", {now, limit})
end

function M.retained(tx: sql.Transaction, horizon: integer, now: integer, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT approval_id FROM bee_approval_requests WHERE state <> 'pending' AND expires_ms < ? AND NOT EXISTS (SELECT 1 FROM bee_approval_grants g WHERE g.approval_id = bee_approval_requests.approval_id AND g.domain <> 'decision' AND g.revoked_at IS NULL AND (g.until_ms IS NULL OR g.until_ms > ?)) AND notice_revision IS NULL AND seq < (SELECT MAX(seq) FROM bee_approval_requests) LIMIT ?",
        {horizon, now, limit})
end

-- The earliest instant after the given one at which stored work becomes due without a
-- write: a request or grant expiring, or one that ended
-- passing its retention horizon. Work already due is read by the pass that settles it.
function M.next_deadline(db: sql.DB, now: integer, retention_ms: integer): (integer?, string?)
    local rows, err = db:query([[SELECT MIN(at) AS at FROM (
        SELECT MIN(expires_ms) AS at FROM bee_approval_requests WHERE state = 'pending' AND expires_ms > ?1
        UNION ALL SELECT MIN(expires_ms) + ?2 FROM bee_approval_requests WHERE state <> 'pending' AND expires_ms + ?2 > ?1
        UNION ALL SELECT MIN(until_ms) FROM bee_approval_grants WHERE state = 'active' AND until_ms > ?1
        UNION ALL SELECT MIN(until_ms) + ?2 FROM bee_approval_grants WHERE until_ms IS NOT NULL AND until_ms + ?2 > ?1
    )]], {now, retention_ms})
    if err or not rows or #rows ~= 1 then return nil, "approval store deadline query failed: " .. tostring(err) end
    local at = rows[1].at
    if at == nil then return nil, nil end
    local deadline = bounds.integer(at)
    if not deadline then return nil, "approval store deadline is corrupt" end
    return deadline, nil
end

function M.forget(tx: sql.Transaction, approval_id: string): string?
    return grants.forget(tx, approval_id) or execute(tx, "DELETE FROM bee_approval_requests WHERE approval_id = ?", {approval_id}, "forget retained request")
end
function M.attention_count(tx: sql.Transaction, workspace: string, now: integer): (integer?, string?)
    local rows, err = query(tx, "SELECT COUNT(*) AS count FROM bee_approval_requests WHERE workspace_id = ? AND state = 'pending' AND expires_ms > ? AND COALESCE(json_extract(contract_json, '$.presentation'), 'inbox') = 'inbox'", {workspace, now})
    if err or not rows or #rows ~= 1 then return nil, err or "count attention" end
    local row = rows[1]
    if type(row.count) ~= "number" or row.count < 0 or row.count ~= math.floor(row.count) then return nil, "attention count is corrupt" end
    return math.floor(row.count), nil
end
function M.waiting(tx: sql.Transaction, thread_id: string, now: integer): ({unknown}?, string?)
    return query(tx, "SELECT approval_id, proposal_json, prompt_json FROM bee_approval_requests WHERE thread_id = ? AND state = 'pending' AND expires_ms > ? AND COALESCE(json_extract(contract_json, '$.presentation'), 'inbox') = 'inbox' ORDER BY created_at, approval_id LIMIT 1", {thread_id, now})
end
-- review_title is the line that names a request to the person, from its stored
-- proposal and prompt.
function M.review_title(item: {[string]: unknown}): string
    local proposal = type(item.proposal_json) == "string" and bounds.object(json.decode(item.proposal_json))
    local payload = proposal and bounds.object(proposal.payload)
    local review = payload and bounds.object(payload.review)
    local prompt = type(item.prompt_json) == "string" and bounds.object(json.decode(item.prompt_json))
    local title = review and bounds.text(review.title, 8192) or prompt and bounds.text(prompt.text, 16384)
    return (title or "Review request"):gsub("%c", " "):sub(1, 160)
end

-- session_pending are the requests the person has yet to answer that concern a
-- session, those of the given thread first. asked marks the session's own:
-- ones that speak for it, and ones its owner filed naming it as origin.
-- on_thread marks the given thread's, which M.waiting lists in this order.
function M.session_pending(tx: sql.Transaction, session_ref: string, owner_actor: string, thread_id: string?, now: integer): ({unknown}?, string?)
    local asked = "COALESCE(requesting_session = ?1 OR (requester_id = ?2 AND json_extract(contract_json, '$.origin.session_id') = ?1), 0)"
    return query(tx, "SELECT approval_id, proposal_json, prompt_json, json_extract(contract_json, '$.origin.attempt_id') AS attempt_id, " ..
        asked .. " AS asked, COALESCE(thread_id = ?3, 0) AS on_thread FROM bee_approval_requests " ..
        "WHERE state = 'pending' AND expires_ms > ?4 AND COALESCE(json_extract(contract_json, '$.presentation'), 'inbox') = 'inbox' " ..
        "AND (thread_id = ?3 OR " .. asked .. ") ORDER BY on_thread DESC, created_at, approval_id LIMIT 64",
        {session_ref, owner_actor, thread_id or sql.NULL, now})
end
function M.attention_target(tx: sql.Transaction, workspace: string, now: integer): (unknown?, string?)
    local rows, err = query(tx, "SELECT approval_id, prompt_json FROM bee_approval_requests WHERE workspace_id = ? AND state = 'pending' AND expires_ms > ? AND COALESCE(json_extract(contract_json, '$.presentation'), 'inbox') = 'inbox' ORDER BY created_at DESC, approval_id DESC LIMIT 1", {workspace, now})
    if err or not rows then return nil, err or "read attention target" end
    return rows[1], nil
end
function M.node_pending_count(tx: sql.Transaction, node: string, now: integer): (integer?, string?)
    local rows, err = query(tx, "SELECT COUNT(*) AS count FROM bee_approval_requests WHERE owner_node = ? AND state = 'pending' AND expires_ms > ? AND COALESCE(json_extract(contract_json, '$.presentation'), 'inbox') = 'inbox'", {node, now})
    if err or not rows or #rows ~= 1 then return nil, err or "count node pending approvals" end
    local count = rows[1].count
    if type(count) ~= "number" or count < 0 or count ~= math.floor(count) then return nil, "node pending approval count is corrupt" end
    return math.floor(count), nil
end
function M.matching_windows(tx: sql.Transaction, owner: string, workspace: string, requester: string, policy: string, digest: string): ({grants.Grant}?, string?)
    local rows, err = query(tx, "SELECT * FROM bee_approval_grants WHERE domain = 'approval_window' AND owner_node = ? AND workspace_id = ? AND requester_id = ? AND json_extract(metadata_json,'$.policy') = ? AND json_extract(metadata_json,'$.scope_digest') = ? ORDER BY json_extract(metadata_json,'$.granted_ms') DESC, grant_id DESC LIMIT 64",
        {owner, workspace, requester, policy, digest})
    if not rows or err then return nil, err end
    local found: {grants.Grant} = {}
    for _, raw in ipairs(rows) do
        local record, decode_error = grants.decode(raw)
        if not record then return nil, decode_error end
        found[#found + 1] = record
    end
    return found, nil
end
function M.window(tx: sql.Transaction, id: string): (windows.Grant?, string?)
    local record, err = grants.read(tx, id)
    if err then return nil, err end
    if not record or record.domain ~= "approval_window" then return nil, nil end
    return windows.from_grant(record)
end
function M.attach_window(tx: sql.Transaction, approval_id: string, grant_id: string, automatic: boolean): string?
    return execute(tx, "UPDATE bee_approval_requests SET window_grant_id = ?, allowed_by_grant = ? WHERE approval_id = ?",
        {grant_id, automatic and grant_id or nil, approval_id}, "record approval window settlement")
end
return M
