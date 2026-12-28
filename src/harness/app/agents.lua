-- MIT. The Agent window's view of the sessions contract: the launchable
-- catalog, one open session and the work given to it. Every call goes through
-- the sessions client, so admission, executors and placement stay behind the
-- contract. Calls are synchronous; the window runs them off its event loop.
local sessions = require("sessions")
local json = require("json")
local funcs = require("funcs")
local thread_record = require("thread_record")
local sessions_protocol = require("sessions_protocol")
local bounds = require("bounds")
local caller = require("caller")
local names = require("names")
local titles = require("titles")
local waiting = require("waiting")
local M = {}
type Snapshot = sessions_protocol.SessionSnapshot
type Workspace = {label: string, folder: string}
type Object = {[string]: unknown}
type Ask = (string, {[string]: unknown}) -> caller.Reply

M.MAX_PAGES = 16
M.MAX_HISTORY_ITEMS = 64
M.MAX_WAIT_REFS = 64
M.UNCONTROLLED = "Session control is not allowed by this bee"

type Fault = {code: string, message: string, retry: string, operation_key: string?}
type Entry = {ref: string, kind: "definition" | "profile", revision: integer?, title: string,
    status: string, ready: boolean, needs_setup: boolean?, reason: string, driver: string?}
type Ranked = {ref: string, title: string, ready: boolean, driver: string?}
type Order = "name" | "driver"
type Listing = {items: {Entry}, unavailable: integer, notes: {string}}
type TurnState = "queued" | "starting" | "working" | "ready" | "failed" | "blocked" | "uncertain" | "budget_exceeded"
type Turn = {work: sessions.Work, input: string, state: TurnState, text: string, progress: string?, cancel_key: string?, segments: {[string]: string}?, tools: {[string]: string}?, diagnostics: string?}
type Verb = "close" | "remove" | "rename"
type Unsent = {text: string, key: string}
-- Wait is what a session waits for, and Awaited names it per session with the
-- request the person is to review.
type Wait = "person" | "reply"
type Waits = {[string]: Wait}
type Awaited = {waits: Waits, reviews: {[string]: waiting.Review}, review_fault: string?}
type Conversation = {review: waiting.Review?, wait_reason: Wait?, node: string?, read_only: boolean?, peer_scope: string?, session: sessions.Session, turns: {Turn}, details: boolean?, access: {string}?, profile: string?, unsent: Unsent?, notice: string, thread_cursor: integer?, keys: {[string]: string}?}

local function describe(fault: Fault?): string
    if not fault then return "sessions contract returned no reason" end
    return fault.message
end

-- explain words why an entry cannot open, from the kind of refusal the
-- catalog reports.
local function explain(candidate: sessions_protocol.Candidate, driver: string?, has: {[string]: boolean}): string
    local reason = candidate.reasons[1] or (candidate.status == "ready" and "" or candidate.status)
    if candidate.status == "ready" or has["configuration:needs_setup"] then return reason end
    if has["login:refused"] then return "Login needed · " .. reason end
    if driver and candidate.status == "missing" then return driver .. " was not found in PATH. Install it, then refresh." end
    if driver and candidate.status == "unconfigured" then return "Run " .. driver .. " to sign in, then refresh." end
    if not has["reason:diagnostic"] then return reason end
    return driver and "This agent cannot run with the current setup. Check its folder and permissions."
        or "This agent's setup is unavailable. Check installation, folder and permissions."
end

-- visible_profiles is the entries a search shows: ready ones first, then in title or
-- driver order. include_unavailable adds those that cannot open.
function M.visible_profiles(listing: Listing, include_unavailable: boolean, query: string, sort: Order?): Listing
    local shown: Listing = {items = {}, unavailable = listing.unavailable, notes = listing.notes}
    local search = query:lower()
    for _, entry in ipairs(listing.items) do
        if (entry.ready or include_unavailable) and (entry.title .. "\n" .. (entry.driver or "")):lower():find(search, 1, true) then shown.items[#shown.items + 1] = entry end
    end
    table.sort(shown.items, function(left: Ranked, right: Ranked): boolean
        if left.ready ~= right.ready then return left.ready end
        if sort == "driver" and left.driver ~= right.driver then return (left.driver or "") < (right.driver or "") end
        if left.title ~= right.title then return left.title < right.title end
        return left.ref < right.ref
    end)
    return shown
end

-- list reads every agent a person may start.
function M.list(client: sessions.Client, include_unavailable: boolean): (Listing?, string?)
    local listing: Listing = {items = {}, unavailable = 0, notes = {}}
    local cursor: string? = nil
    for _ = 1, M.MAX_PAGES do
        local page, fault = client:catalog({include_unavailable = true, cursor = cursor})
        if not page then return nil, describe(fault) end
        for _, candidate in ipairs(page.items) do
            local has: {[string]: boolean} = {}
            local driver: string? = nil
            for _, feature in ipairs(candidate.features) do
                has[feature] = true
                driver = feature:match("^driver:(.+)$") or driver
            end
            if has["presentation:start_menu"] then
                local ready = candidate.status == "ready"
                if not ready then listing.unavailable = listing.unavailable + 1 end
                listing.items[#listing.items + 1] = {ref = candidate.ref, kind = candidate.kind, revision = candidate.revision, title = candidate.title,
                    status = candidate.status, ready = ready, needs_setup = has["configuration:needs_setup"] == true, reason = explain(candidate, driver, has), driver = driver}
            end
        end
        for _, diagnostic in ipairs(page.diagnostics) do listing.notes[#listing.notes + 1] = describe(diagnostic) end
        cursor = page.next
        if not cursor then break end
    end
    return M.visible_profiles(listing, include_unavailable, ""), nil
end

function M.profile_drivers(listing: Listing): {{definition_ref: string, title: string}}
    local choices: {{definition_ref: string, title: string}} = {}
    for _, entry in ipairs(listing.items) do
        if entry.kind == "definition" and (entry.status == "ready" or entry.status == "unconfigured") then
            choices[#choices + 1] = {definition_ref = entry.ref, title = entry.title}
        end
    end
    return choices
end

-- A session on screen: the driver it runs, then its title, which is its
-- profile's name unless the person named the session.
function M.label(driver: string?, title: string): string
    return titles.join({driver, title})
end

local function conversation(session: sessions.Session): Conversation
    local turns: {Turn} = {}
    return {session = session, turns = turns, notice = "", thread_cursor = 0}
end

-- The key identifies one open operation: retrying the same key returns the
-- same session, never a second one.
function M.open(client: sessions.Client, definition: string, profile: {id: string, revision: integer}?,
    key: string, workspace: string?, overrides: {name: string?, role: string?, workdir: sessions_protocol.Workdir?, worktree: string?, account: string?, resume_ref: string?}?): (Conversation?, string?)
    local session, fault = client:open({definition = definition, profile = profile, workspace = workspace, overrides = overrides, operation_key = key})
    if not session then return nil, describe(fault) end
    return conversation(session), nil
end

function M.reopen(client: sessions.Client, previous: sessions_protocol.SessionSnapshot, key: string): (Conversation?, string?)
    if not previous.definition then return nil, "This session has no agent definition" end
    return M.open(client, previous.definition, previous.saved_profile, key, previous.workspace)
end

-- Sends text as one unit of work. A failed send keeps its key, so submitting
-- the same text again resolves the earlier attempt instead of duplicating it.
function M.submit(conv: Conversation, text: string, new_key: () -> string): boolean
    if conv.read_only then conv.notice = "Read-only · messaging is not allowed by this bee"; return false end
    local unsent = conv.unsent
    if not unsent or unsent.text ~= text then unsent = {text = text, key = new_key()} end
    conv.unsent = unsent
    local work, fault = conv.session:send({input = text, operation_key = unsent.key})
    if not work then
        conv.notice = describe(fault)
        return false
    end
    conv.unsent, conv.notice = nil, ""
    conv.turns[#conv.turns + 1] = {work = work, input = text, state = "queued", text = ""}
    if #conv.turns > M.MAX_HISTORY_ITEMS then table.remove(conv.turns, 1) end
    return true
end

-- controls says whether a session's bee lets the person control it.
function M.controls(node: string?, scope: string?): boolean return not node or scope == "open" end
-- control closes, removes or renames one session and returns why it was
-- refused. Removing stops its agent first and takes its history along unless
-- its thread is shared; an empty name returns the automatic title. The key
-- makes a retry resolve the same operation.
function M.control(client: sessions.Client, verb: Verb, target: Snapshot, key: string, name: string?): string?
    local done: unknown, fault: Fault? = nil, nil
    if verb == "close" then done, fault = client:close({session = target.session, incarnation = target.incarnation, operation_key = key})
    elseif verb == "remove" then done, fault = client:remove({session = target.session, history = target.thread_shared ~= true or nil, operation_key = key})
    else done, fault = client:rename({session = target.session, name = name or "", operation_key = key}) end
    return not done and describe(fault) or nil
end

-- removal_message asks to delete a session and its history, on two lines:
-- the question, then its keys. A thread shared with others keeps its history.
function M.removal_message(title: string, lifecycle: string, shared: boolean): string
    local stopped = lifecycle ~= "closed" and " · its agent stops first" or ""
    if shared then
        return "Delete " .. title .. "? Other sessions, apps or peers share its thread, so its history stays.\n"
            .. "Enter deletes · Esc cancels" .. stopped
    end
    return "Delete " .. title .. " and its history?\nEnter deletes · Esc cancels" .. stopped
end

-- rename_message shows the name line being typed for a session, with its
-- cursor, then its keys.
function M.rename_message(title: string, line: string): string
    return "Rename " .. title .. ": " .. line .. "\nEnter saves · an empty name returns the automatic title · Esc keeps the name"
end

local function render(value: unknown): string
    if type(value) == "string" then return value end
    local object = bounds.object(value)
    if object and type(object.text) == "string" then return object.text end
    if object and type(object.message) == "string" then return object.message end
    if value == nil then return "Completed" end
    return "Completed · structured result"
end

local function settle(turn: Turn, observed: unknown)
    local await = observed
    if await.tag == "ready" then
        turn.progress = nil
        local result = await.result
        if result.outcome == "succeeded" then
            turn.state, turn.text = "ready", render(result.value)
        elseif result.outcome == "budget_exceeded" then
            turn.state, turn.text = "budget_exceeded", result.evidence.summary
        else
            local fault = result.error
            turn.state, turn.text = "failed", tostring(result.outcome) .. ": " .. (fault and (fault.code .. ": " .. fault.message) or describe(nil))
        end
    elseif await.tag == "blocked" then
        local blocker = await.blocker
        turn.state, turn.text = "blocked", tostring(blocker.message)
    elseif await.tag == "uncertain" then
        local evidence = await.evidence
        turn.state, turn.text = "uncertain", tostring(evidence.summary)
    end
end

function M.placement_progress(raw: unknown): ({state: TurnState, cause: string?}?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "placement observation must be an object" end
    if value.execution_state == "starting" then return {state = "starting"}, nil end
    if value.execution_state == "running" then return {state = "working"}, nil end
    if value.execution_state == "start_failed" then
        local cause = bounds.text(value.start_failure, 4096)
        if not cause then return nil, "failed startup observation omitted its cause" end
        return {state = "failed", cause = cause}, nil
    end
    return nil, "placement observation has no startup transition"
end
function M.preparation_progress(raw: unknown): ({state: "starting", detail: string}?, string?)
    local data = bounds.object(raw)
    if not data or bounds.fields(data, {"type", "segment_id", "operation", "channel", "text"})
        or data.type ~= "text" or data.segment_id ~= "executor-progress" or data.operation ~= "replace" or data.channel ~= "progress" then
        return nil, "executor preparation progress has invalid fields"
    end
    local detail = bounds.text(data.text, 4096)
    if not detail then return nil, "executor preparation progress has invalid detail" end
    return {state = "starting", detail = detail}, nil
end
-- observe adds what a session event reports to its turn and returns why it
-- could not be read.
local function observe(turn: Turn, kind: unknown, data: Object): string?
    local running = turn.state == "queued" or turn.state == "starting" or turn.state == "working"
    if kind == "text" and data.segment_id == "executor-stderr" and type(data.text) == "string" then
        turn.diagnostics = ((turn.diagnostics or "") .. data.text):sub(-4096)
    elseif kind == "extension" and data.event_name == "bee.placement.attempt" and data.event_revision == "1" and type(data.payload_json) == "string" then
        local payload, parse_error = json.decode(data.payload_json)
        if parse_error then return "placement observation: " .. tostring(parse_error) end
        local progress, progress_error = M.placement_progress(payload)
        if not progress then return progress_error end
        if not running then return nil end
        turn.state = progress.state
        if progress.state ~= "starting" then turn.progress = nil end
        turn.text = progress.cause or turn.text
    elseif kind == "text" and running and data.channel == "progress" then
        if data.segment_id ~= "executor-progress" then return nil end
        local progress, progress_error = M.preparation_progress(data)
        if not progress then return progress_error end
        turn.state, turn.progress = progress.state, progress.detail
    elseif kind == "text" and running and type(data.text) == "string" and #data.text <= 65536 then
        local segment = bounds.id(data.segment_id) or "answer"
        local pieces = turn.segments or {}
        pieces[segment] = (data.operation == "append" and pieces[segment] or "") .. data.text
        turn.segments = pieces
        local keys: {string}, values: {string} = {}, {}
        for key in pairs(pieces) do keys[#keys + 1] = key end
        table.sort(keys)
        for index, key in ipairs(keys) do values[index] = pieces[key] end
        turn.text = table.concat(values, "\n"):sub(-65536)
    elseif type(data.call_id) == "string" and (kind == "tool.call" or kind == "tool.result") then
        local tools = turn.tools or {}
        if kind == "tool.call" and type(data.tool_name) == "string" then tools[data.call_id] = "Tool: " .. data.tool_name
        elseif kind == "tool.result" and type(data.outcome) == "string" then tools[data.call_id] = (tools[data.call_id] or "Tool") .. " · " .. data.outcome end
        turn.tools = tools
    end
    return nil
end
local function observe_thread(conv: Conversation)
    local thread = conv.session.snapshot.thread_ref
    if conv.node or not thread then return end
    local reply = caller.new(funcs.call):invoke("bee.threads.binding:read_after", {thread_id = thread, cursor = conv.thread_cursor or 0, limit = 64})
    local page = reply and reply.ok and bounds.object(reply.value)
    local rows = page and bounds.array(page.records, 64)
    local cursor = page and bounds.count(page.scanned_through)
    if not rows or not cursor then return end
    for _, raw in ipairs(rows) do
        local envelope = thread_record.decode(raw)
        local extension = envelope and envelope.kind == "observation" and envelope.body.type == "extension" and envelope.body.data
        local event = extension and extension.event_name == "bee.sessions.event" and bounds.object((json.decode(extension.payload_json)))
        local detail = event and event.kind == "turn.observation" and bounds.object(event.data)
        local observation = detail and bounds.object(detail.observation)
        local data = observation and bounds.object(observation.data)
        for _, turn in ipairs(conv.turns) do
            if event and observation and data and event.subject == turn.work:ref() then conv.notice = observe(turn, observation.type, data) or conv.notice end
        end
    end
    conv.thread_cursor = cursor
end

-- look reads one turn without waiting and returns why it could not. A bee that only lets the person read
-- answers its state; await would take part in the work.
local function look(turn: Turn, read_only: boolean?): string?
    if not read_only then
        local observed, fault = turn.work:await({timeout_ms = 0})
        if not observed then return describe(fault) end
        if observed.tag ~= "pending" then settle(turn, observed); return nil end
    end
    local state, fault = turn.work:state()
    if not read_only then
        if turn.state ~= "starting" then turn.state = state and state.phase == "queued" and "queued" or "working" end
    elseif not state then return describe(fault)
    elseif state.phase == "settled" then settle(turn, {tag = "ready", result = state.result})
    elseif state.blocker then settle(turn, {tag = "blocked", blocker = state.blocker})
    elseif state.uncertainty then settle(turn, {tag = "uncertain", evidence = state.uncertainty})
    else turn.state = state.phase == "queued" and "queued" or state.phase == "reserved" and "starting" or "working" end
    return nil
end

-- wait_label words a wait as a session's state; a stall stays named beside a
-- request that does not explain it.
function M.wait_label(wait: Wait?, activity: string?): string?
    local label: string? = nil
    if wait == "person" then label = "waiting for you" elseif wait == "reply" then label = "waiting for a reply" end
    if label and activity == "stalled" then return "stalled · " .. label end
    return label
end

-- wait_short is the wait in the width of the sidebar rail.
function M.wait_short(wait: Wait?): string?
    if wait == "person" then return "needs you" end
    if wait == "reply" then return "awaiting" end
    return nil
end

-- waits reads what each of this bee's sessions waits for. With review it names
-- one session and also reads the request waiting on its thread.
function M.waits(refs: {string}, review: boolean?): (Awaited?, string?)
    local found: Awaited = {waits = {}, reviews = {}}
    for first = 1, #refs, M.MAX_WAIT_REFS do
        local batch: {string} = {}
        for index = first, math.min(#refs, first + M.MAX_WAIT_REFS - 1) do batch[#batch + 1] = refs[index] end
        local raw, err = funcs.call("bee.threads.sessions.binding:waits", {sessions = batch, review = review})
        if err then return nil, tostring(err) end
        local reply = bounds.object(raw)
        local value = reply and reply.ok == true and bounds.object(reply.value)
        local waits = value and bounds.object(value.waits)
        local reviews = value and bounds.object(value.reviews)
        if not waits or not reviews then
            local fault = reply and bounds.object(reply.error)
            return nil, fault and bounds.text(fault.message, 512) or "session waits are unavailable"
        end
        found.review_fault = bounds.text(value.review_fault, 512)
        for session, wait in pairs(waits) do
            if wait == "person" then found.waits[session] = "person" elseif wait == "reply" then found.waits[session] = "reply" end
        end
        for session, review in pairs(reviews) do
            local item = bounds.object(review)
            local id, title = item and bounds.id(item.approval_id), item and bounds.line(item.title, 160)
            if id and title then found.reviews[session] = {approval_id = id, title = title} end
        end
    end
    return found, nil
end

-- concerns says whether an approval event is this conversation's own.
function M.concerns(conv: Conversation, event: unknown): boolean
    return waiting.concerns(event, conv.session.snapshot.thread_ref, conv.session:ref(), conv.review and conv.review.approval_id)
end

-- Reads the session snapshot and observes each unsettled turn without waiting.
function M.refresh(conv: Conversation): boolean
    local current, fault = conv.session:get()
    if not current then
        conv.notice = describe(fault)
        return false
    end
    conv.session, conv.notice = current, ""
    for _, turn in ipairs(conv.turns) do
        if bounds.member(turn.state, {"queued", "starting", "working", "blocked", "uncertain"}) then
            conv.notice = look(turn, conv.read_only) or conv.notice
        end
    end
    observe_thread(conv)
    if not conv.node then
        local ref = conv.session:ref()
        local found, err = M.waits({ref}, true)
        if not found then conv.notice = err or conv.notice
        else
            conv.wait_reason = found.waits[ref]
            if found.review_fault then conv.notice = found.review_fault
            else conv.review = found.reviews[ref] end
        end
    end
    if not conv.node and conv.notice == "" then conv.notice = conv.session.snapshot.admission_refusal or "" end
    return true
end

function M.resume(client: sessions.Client, ref: string, node: string?, scope: string?): (Conversation?, string?)
    local session, fault = client:get(ref)
    if not session then return nil, describe(fault) end
    local conv = conversation(session)
    conv.node, conv.read_only, conv.peer_scope = node, node ~= nil and scope == "list", scope
    local turns = conv.turns
    local cursor: integer? = nil
    for _ = 1, M.MAX_PAGES do
        local page, history_fault = session:history({cursor = cursor})
        if not page then conv.notice = describe(history_fault); break end
        for _, item in ipairs(page.items) do
            local work, work_fault = client:work(item.work)
            if not work then return nil, describe(work_fault) end
            local turn: Turn = {work = work, input = render(item.input), state = "queued", text = ""}
            turns[#turns + 1] = turn
            if #turns > M.MAX_HISTORY_ITEMS then table.remove(turns, 1) end
        end
        cursor = page.next
        if not cursor then break end
    end
    M.refresh(conv)
    return conv, nil
end

function M.home(ref: string): string?
    return ref:match("^bs:[^:]+:([^:]+):")
end
function M.workspace(id: string, ask: Ask): Workspace?
    local reply = ask("bee.node.binding:read", {workspace_id = id})
    if not reply.ok then return nil end
    local value = bounds.object(reply.value)
    local row = value and bounds.object(value.workspace)
    if not row or row.workspace_id ~= id then return nil end
    local label = bounds.line(row.label, 240)
    local path = bounds.subpath(row.subpath)
    if not label or not path then return nil end
    return {label = label ~= "" and label or names.label(id), folder = path ~= "" and path or "Workspace root"}
end

-- directory lists the sessions in workspace (every permitted workspace when
-- nil), open sessions first; closed sessions only when include_closed.
function M.directory(client: sessions.Client, workspace: string?, include_closed: boolean?): ({Snapshot}?, string?)
    local rows: {Snapshot} = {}
    local cursor: string? = nil
    for _ = 1, M.MAX_PAGES do
        local page, fault = client:list({cursor = cursor})
        if not page then return nil, describe(fault) end
        for _, item in ipairs(page.items) do
            local home = M.home(item.session)
            if (not workspace or home == workspace) and (include_closed or item.lifecycle ~= "closed") then rows[#rows + 1] = item end
        end
        if not page.next then
            table.sort(rows, function(left: Snapshot, right: Snapshot): boolean
                if (left.lifecycle == "closed") ~= (right.lifecycle == "closed") then return left.lifecycle ~= "closed" end
                return left.execution.evidence_at > right.execution.evidence_at
            end)
            return rows, nil
        end
        cursor = page.next
    end
    return rows, "More sessions are available; narrow the workspace filter"
end

local function stop_turn(conv: Conversation): Turn?
    local chosen: Turn? = nil
    for _, turn in ipairs(conv.turns) do
        if turn.state == "working" or turn.state == "blocked" or turn.state == "uncertain" then chosen = turn; break end
        if not chosen and turn.state == "queued" then chosen = turn end
    end
    return chosen
end
function M.current_work(conv: Conversation): string?
    local chosen = stop_turn(conv)
    return chosen and chosen.work:ref() or nil
end
function M.stop(conv: Conversation, new_key: () -> string, expected_work: string?): boolean
    local chosen = stop_turn(conv)
    if expected_work and (not chosen or chosen.work:ref() ~= expected_work) then conv.notice = "Current work changed; review it again"; return false end
    if not chosen then conv.notice = "No current work to stop"; return false end
    if not M.controls(conv.node, conv.peer_scope) then conv.notice = M.UNCONTROLLED; return false end
    chosen.cancel_key = chosen.cancel_key or new_key()
    local key = chosen.cancel_key
    local done, fault = chosen.work:cancel({operation_key = key, reason = "Stopped from Agents"})
    conv.notice = done and "Stop requested; waiting for the recorded outcome" or describe(fault)
    return done ~= nil
end

function M.pending(conv: Conversation): boolean
    for _, turn in ipairs(conv.turns) do
        if turn.state == "queued" or turn.state == "starting" or turn.state == "working" or turn.state == "blocked" then return true end
    end
    return false
end

return M
