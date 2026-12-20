-- MIT. SQL access for approval requests, their history and workspace feed.
local sql = require("sql")
local bounds = require("bounds")
local windows = require("windows")
local grants = require("grants")
local lifecycle = require("lifecycle")
local M = {}
type NewRequest = {
    approval_id: string, owner_node: string, owner_incarnation: integer, workspace_id: string,
    requester_id: string, requester_key: string, request_digest: string, request_kind: string,
    policy: string, proposal_json: string, proposal_digest: string, prompt_json: string,
    response_schema_json: string, thread_id: string?, binding_json: string?, expires_ms: integer,
    expires_at: string, created_at: string, contract_version: integer, contract_json: string,
    reviewed_digest: string, effect_admission_ms: integer, requesting_session: string?,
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

function M.authority(tx: sql.Transaction, owner_node: string): (unknown?, boolean, string?)
    local found, err = query(tx, "SELECT incarnation FROM bee_approval_authority WHERE owner_node = ?", {owner_node})
    if err then return nil, false, err end
    if not found or #found == 0 then return nil, false, nil end
    local values = found and bounds.object(found[1]) or nil
    if not values then return nil, true, nil end
    return values.incarnation, true, nil
end

function M.write_authority(tx: sql.Transaction, owner_node: string, incarnation: integer, established_at: string): string?
    return execute(tx, "INSERT INTO bee_approval_authority (owner_node, incarnation, established_at) VALUES (?, ?, ?) ON CONFLICT(owner_node) DO UPDATE SET incarnation = excluded.incarnation, established_at = excluded.established_at",
        {owner_node, incarnation, established_at}, "establish authority incarnation")
end

function M.insert_request(tx: sql.Transaction, value: NewRequest): string?
    return execute(tx, "INSERT INTO bee_approval_requests (approval_id, owner_node, owner_incarnation, workspace_id, requester_id, requester_key, request_digest, request_kind, policy, proposal_json, proposal_digest, prompt_json, response_schema_json, thread_id, binding_json, revision, state, expires_ms, expires_at, created_at, updated_at, contract_version, contract_json, reviewed_digest, effect_admission_ms, requesting_session) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 'pending', ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        {value.approval_id, value.owner_node, value.owner_incarnation, value.workspace_id, value.requester_id, value.requester_key,
            value.request_digest, value.request_kind, value.policy, value.proposal_json, value.proposal_digest, value.prompt_json,
            value.response_schema_json, value.thread_id or sql.NULL, value.binding_json or sql.NULL, value.expires_ms, value.expires_at,
            value.created_at, value.created_at, value.contract_version, value.contract_json, value.reviewed_digest,
            value.effect_admission_ms, value.requesting_session or sql.NULL}, "record approval request")
end

function M.insert_history(tx: sql.Transaction, approval_id: string, revision: integer, state: string, decision: string?,
    actor_id: string, reason: string, at: string): string?
    return execute(tx, "INSERT INTO bee_approval_history (approval_id, revision, state, decision, actor_id, reason, at) VALUES (?, ?, ?, ?, ?, ?, ?)",
        {approval_id, revision, state, decision, actor_id, reason, at}, "record approval history")
end

function M.insert_inbox(tx: sql.Transaction, workspace_id: string, approval_id: string, revision: integer, at: string): string?
    return execute(tx, "INSERT INTO bee_approval_inbox (workspace_id, approval_id, revision, at) VALUES (?, ?, ?, ?)",
        {workspace_id, approval_id, revision, at}, "record inbox change")
end

function M.transition(tx: sql.Transaction, approval_id: string, revision: integer, state: string, decision: string?,
    decider_id: string?, decided_at: string?, response_json: string?, decision_json: string?, updated_at: string): string?
    return execute(tx, "UPDATE bee_approval_requests SET revision = ?, state = ?, decision = ?, decider_id = ?, decided_at = ?, response_json = ?, decision_json = ?, updated_at = ? WHERE approval_id = ? AND state = 'pending' AND revision = ?",
        {revision, state, decision or sql.NULL, decider_id or sql.NULL, decided_at or sql.NULL, response_json or sql.NULL, decision_json or sql.NULL, updated_at, approval_id, revision - 1}, "settle approval request")
end

function M.validate_effect(tx: sql.Transaction, approval_id: string, incarnation: integer, actor: string, at: string): string?
    return execute(tx, "UPDATE bee_approval_requests SET validated_incarnation = ?, validated_by = ?, validated_at = ?, updated_at = ? WHERE approval_id = ?",
        {incarnation, actor, at, at, approval_id}, "record approval validation")
end

function M.consume(tx: sql.Transaction, approval_id: string, actor: string, effect_key: string, at: string): string?
    return execute(tx, "UPDATE bee_approval_requests SET consumer_id = ?, consumed_effect = ?, consumed_at = ?, updated_at = ? WHERE approval_id = ? AND consumed_effect IS NULL",
        {actor, effect_key, at, at, approval_id}, "consume approval")
end

function M.complete_effect(tx: sql.Transaction, approval_id: string, completed_at: string, result_json: string, updated_at: string, state: string?): string?
    local effect, read_error = lifecycle.read(tx, approval_id)
    if not effect then return read_error end
    local lifecycle_error = lifecycle.complete(tx, approval_id, state or (effect.state == "canceled" and "canceled" or "succeeded"), result_json, updated_at)
    if lifecycle_error then return lifecycle_error end
    local ack_error = lifecycle.ack_effect(tx, approval_id, updated_at)
    if ack_error then return ack_error end
    return execute(tx, "UPDATE bee_approval_requests SET effect_completed_at = ?, effect_result_json = ?, updated_at = ? WHERE approval_id = ? AND effect_completed_at IS NULL",
        {completed_at, result_json, updated_at, approval_id}, "complete approval effect")
end

function M.project_effect(tx: sql.Transaction, approval_id: string, workspace: string, revision: integer,
    state: string, decision: string?, actor: string, outcome: string, at: string): string?
    local problem = execute(tx, "UPDATE bee_approval_requests SET revision = ?, updated_at = ? WHERE approval_id = ? AND revision = ?",
        {revision + 1, at, approval_id, revision}, "advance effect projection")
    if problem then return problem end
    problem = M.insert_history(tx, approval_id, revision + 1, state, decision, actor, "effect " .. outcome, at)
    if problem then return problem end
    return M.insert_inbox(tx, workspace, approval_id, revision + 1, at)
end

function M.oldest_inbox(tx: sql.Transaction, workspace_id: string): (unknown?, string?)
    local found, err = query(tx, "SELECT MIN(seq) AS seq FROM bee_approval_inbox WHERE workspace_id = ?", {workspace_id})
    if err then return nil, err end
    local values = found and bounds.object(found[1]) or nil
    if not values then return nil, nil end
    return values.seq, nil
end

function M.inbox_after(tx: sql.Transaction, workspace_id: string, after: integer, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT seq, approval_id, revision, at FROM bee_approval_inbox WHERE workspace_id = ? AND seq > ? ORDER BY seq LIMIT ?",
        {workspace_id, after, limit})
end

-- The attention cursor is the last change the approval owner announced.
function M.attention_cursor(tx: sql.Transaction): (integer?, string?)
    local found, err = query(tx, "SELECT announced_seq FROM bee_approval_attention WHERE id = 1", {})
    if err then return nil, err end
    local row = found and bounds.object(found[1])
    local seq = row and bounds.count(row.announced_seq)
    if seq == nil then return nil, "approval attention cursor is missing" end
    return seq, nil
end
function M.set_attention_cursor(tx: sql.Transaction, seq: integer): string?
    return execute(tx, "UPDATE bee_approval_attention SET announced_seq = ? WHERE id = 1 AND announced_seq < ?", {seq, seq}, "advance attention cursor")
end
function M.changes_after(tx: sql.Transaction, after: integer, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT seq, approval_id, revision FROM bee_approval_inbox WHERE seq > ? ORDER BY seq LIMIT ?", {after, limit})
end

function M.inbox_head(tx: sql.Transaction): (unknown?, boolean, string?)
    local found, err = query(tx, "SELECT seq FROM sqlite_sequence WHERE name = 'bee_approval_inbox'", {})
    if err then return nil, false, err end
    if not found or #found == 0 then return nil, false, nil end
    local values = bounds.object(found[1])
    if not values then return nil, true, nil end
    return values.seq, true, nil
end

function M.snapshot(tx: sql.Transaction, owner_node: string, workspace_id: string, after_key: string, limit: integer): ({unknown}?, string?)
    return query(tx, [[SELECT r.*, (SELECT MAX(i.seq) FROM bee_approval_inbox i WHERE i.approval_id = r.approval_id) AS last_sequence
        FROM bee_approval_requests r WHERE r.owner_node = ? AND r.workspace_id = ? AND r.approval_id > ? ORDER BY r.approval_id LIMIT ?]],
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

function M.due(tx: sql.Transaction, now: integer, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT * FROM bee_approval_requests WHERE state = 'pending' AND expires_ms <= ? ORDER BY expires_ms LIMIT ?", {now, limit})
end

function M.retained(tx: sql.Transaction, horizon: integer, now: integer, limit: integer): ({unknown}?, string?)
    return query(tx, "SELECT approval_id FROM bee_approval_requests WHERE state <> 'pending' AND expires_ms < ? AND NOT EXISTS (SELECT 1 FROM bee_approval_grants g WHERE g.approval_id = bee_approval_requests.approval_id AND g.domain <> 'decision' AND g.revoked_at IS NULL AND (g.until_ms IS NULL OR g.until_ms > ?)) AND NOT EXISTS (SELECT 1 FROM bee_approval_events e WHERE e.approval_id = bee_approval_requests.approval_id AND e.acknowledged_at IS NULL) AND NOT EXISTS (SELECT 1 FROM bee_approval_effects f WHERE f.approval_id = bee_approval_requests.approval_id AND f.state NOT IN ('succeeded','failed','canceled')) AND NOT EXISTS (SELECT 1 FROM bee_approval_outbox o WHERE o.approval_id = bee_approval_requests.approval_id AND o.acknowledged_at IS NULL) LIMIT ?",
        {horizon, now, limit})
end

-- The earliest instant after the given one at which stored work becomes due without a
-- write: a request or effect admission expiring, an outbox row reaching its
-- attempt time or lease end, or a settled request or grant passing its
-- retention horizon. Work already due is read by the pass that settles it.
function M.next_deadline(db: sql.DB, now: integer, retention_ms: integer): (integer?, string?)
    local rows, err = db:query([[SELECT MIN(at) AS at FROM (
        SELECT MIN(expires_ms) AS at FROM bee_approval_requests WHERE state = 'pending' AND expires_ms > ?1
        UNION ALL SELECT MIN(r.effect_admission_ms) FROM bee_approval_requests r JOIN bee_approval_effects e ON e.approval_id = r.approval_id
            WHERE e.state IN ('authorized','reserved') AND r.effect_admission_ms > ?1
        UNION ALL SELECT MIN(due) FROM (SELECT MAX(next_attempt_ms, COALESCE(lease_until_ms, 0)) AS due FROM bee_approval_outbox
            WHERE acknowledged_at IS NULL AND exhausted_at IS NULL) WHERE due > ?1
        UNION ALL SELECT MIN(expires_ms) + ?2 FROM bee_approval_requests WHERE state <> 'pending' AND expires_ms + ?2 > ?1
        UNION ALL SELECT MIN(until_ms) + ?2 FROM bee_approval_grants WHERE domain IN ('decision','approval_window') AND until_ms IS NOT NULL AND until_ms + ?2 > ?1
    )]], {now, retention_ms})
    if err or not rows or #rows ~= 1 then return nil, "approval store deadline query failed: " .. tostring(err) end
    local at = rows[1].at
    if at == nil then return nil, nil end
    local deadline = bounds.integer(at)
    if not deadline then return nil, "approval store deadline is corrupt" end
    return deadline, nil
end

function M.forget(tx: sql.Transaction, approval_id: string): string?
    for _, statement in ipairs({"DELETE FROM bee_approval_events WHERE approval_id = ?", "DELETE FROM bee_approval_effects WHERE approval_id = ?", "DELETE FROM bee_approval_grants WHERE domain = 'decision' AND approval_id = ? AND NOT EXISTS (SELECT 1 FROM bee_approval_requests r WHERE r.window_grant_id = bee_approval_grants.grant_id AND r.approval_id <> bee_approval_grants.approval_id)", "DELETE FROM bee_approval_outbox WHERE approval_id = ?", "DELETE FROM bee_approval_inbox WHERE approval_id = ?",
        "DELETE FROM bee_approval_history WHERE approval_id = ?", "DELETE FROM bee_approval_requests WHERE approval_id = ?"}) do
        local err = execute(tx, statement, {approval_id}, "forget retained request")
        if err then return err end
    end
    return nil
end

function M.forget_grants(tx: sql.Transaction, horizon: integer): string?
    return execute(tx, [[DELETE FROM bee_approval_grants WHERE domain IN ('decision','approval_window') AND until_ms < ?
        AND NOT EXISTS (SELECT 1 FROM bee_approval_requests r WHERE r.approval_id = bee_approval_grants.approval_id OR r.window_grant_id = bee_approval_grants.grant_id)]], {horizon}, "forget retained grants")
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
function M.active_windows(tx: sql.Transaction, owner: string, workspace: string, actor: string, definition: string?, now: integer, after: string): ({windows.Grant}?, string?)
    local rows, err = query(tx, "SELECT * FROM bee_approval_grants WHERE domain = 'approval_window' AND owner_node = ? AND workspace_id = ? AND (granted_by = ? OR granted_definition = ?) AND state = 'active' AND revoked_at IS NULL AND until_ms > ? AND grant_id > ? ORDER BY grant_id LIMIT 65",
        {owner, workspace, actor, definition, now, after})
    if not rows or err then return nil, err end
    local found: {windows.Grant} = {}
    for _, raw in ipairs(rows) do
        local record, decode_error = grants.decode(raw)
        if not record then return nil, decode_error end
        local window, window_error = windows.from_grant(record)
        if not window then return nil, window_error end
        found[#found + 1] = window
    end
    return found, nil
end
function M.consumed_decision(tx: sql.Transaction, approval: string, workspace: string, consumer: string, effect: string): (unknown?, string?)
    local rows, err = query(tx, [[SELECT proposal_json, decider_id, decision_json, decided_at
        FROM bee_approval_requests
        WHERE approval_id=? AND workspace_id=? AND state='decided' AND decision='approved'
        AND consumer_id=? AND consumed_effect=?]], {approval, workspace, consumer, effect})
    if not rows or err then return nil, err end
    if #rows ~= 1 then return nil, nil end
    return rows[1], nil
end
return M
