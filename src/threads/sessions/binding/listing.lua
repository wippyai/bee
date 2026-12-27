-- MIT. The listing of the sessions a caller sees, and what needs attention.
local sql = require("sql")
local bounds = require("bounds")
local access = require("access")
local transaction = require("transaction")
local json = require("json")
local catalog_service = require("catalog_service")
local session_store = require("session_store")
local protocol = require("protocol")
local replies = require("replies")
local M = {}
type Reply = replies.Reply
type Result = replies.Result
type Principal = replies.Principal
local object = bounds.object
local fail, unavailable, succeed = replies.fail, replies.unavailable, replies.succeed
local request_input, ref = replies.request_input, replies.ref
local MAX_CURSOR_BYTES = 2048
-- LIST_PAGE_BYTES is the published bound of one reply value; a page carries
-- as many sessions as fit under it with its cursor.
M.LIST_PAGE_BYTES = 65536
local LIST_PAGE_OVERHEAD_BYTES = 512
function M.list(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    if bounds.fields(request, {"filter", "cursor"}) then return fail("INVALID", "list accepts only filter and cursor") end
    local filter = object(request.filter)
    if request.filter ~= nil and (not filter or bounds.fields(filter, {"lifecycle", "activity", "workspace", "definition"})) then
        return fail("INVALID", "session filter is malformed")
    end
    local lifecycle = filter and filter.lifecycle or nil
    if lifecycle ~= nil and lifecycle ~= "opening" and lifecycle ~= "active" and lifecycle ~= "suspended"
        and lifecycle ~= "closing" and lifecycle ~= "closed" then return fail("INVALID", "lifecycle filter is invalid") end
    local activity = filter and filter.activity or nil
    if activity ~= nil and activity ~= "idle" and activity ~= "working" and activity ~= "blocked" and activity ~= "stalled" then
        return fail("INVALID", "activity filter is invalid")
    end
    local workspace = filter and filter.workspace or nil
    local definition = filter and filter.definition or nil
    if (workspace ~= nil and not bounds.id(workspace)) or (definition ~= nil and not ref(definition)) then return fail("INVALID", "workspace or definition filter is invalid") end
    local cursor = request.cursor == nil and nil or bounds.line(request.cursor, MAX_CURSOR_BYTES)
    if request.cursor ~= nil and not cursor then return fail("INVALID", "cursor is invalid") end
    -- Every session of the page is read in one snapshot; the registry says
    -- after it whether each one's driver receives work.
    local found: {session_store.Description} = {}
    local following: string? = nil
    local read = replies.read(function(tx: sql.Transaction, who: Principal): Result
        local page, refused = session_store.scan(tx, who, bounds.id(workspace), cursor, session_store.MAX_SCAN)
        if not page then return assert(refused) end
        following = page.next
        for index, session in ipairs(page.items) do
            local current, unreadable = session_store.describe(tx, access.visible(who, session), session)
            if not current then return assert(unreadable) end
            found[index] = current
        end
        return transaction.success(nil, false)
    end)
    if not read.ok then return replies.answer(read) end
    local items: {protocol.SessionSnapshot} = {}
    -- The page stays within one published reply value: once the next session
    -- would not fit, the page ends after the last session scanned.
    local size = LIST_PAGE_OVERHEAD_BYTES
    local scanned: string? = nil
    local delivers: {[string]: boolean} = {}
    for _, session in ipairs(found) do
        local current = replies.snapshot(session)
        if (lifecycle == nil or current.lifecycle == lifecycle) and (activity == nil or current.activity == activity)
            and (definition == nil or current.definition == definition) then
            local route = current.definition
            if route then
                if delivers[route] == nil then delivers[route] = catalog_service.delivery_refusal(route) == nil end
                current.can_receive_work = delivers[route]
            end
            local encoded = json.encode(current)
            if not encoded then return unavailable("a listed session is not encodable", nil) end
            if size + #encoded + 1 > M.LIST_PAGE_BYTES then
                if not scanned then return unavailable("one session exceeds the list page bound", nil) end
                return succeed({items = items, next = scanned})
            end
            size = size + #encoded + 1
            items[#items + 1] = current
        end
        scanned = current.session
    end
    return succeed({items = items, next = following})
end

-- Read-only display summary for the caller's workspace. No control actions.
function M.attention_count(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local who = access.sessions_principal()
    if not who or request.workspace_id ~= who.workspace
        or bounds.fields(request, {"workspace_id"}) then return fail("DENIED", "attention summary requires the caller's workspace") end
    local count = 0
    local cursor: string? = nil
    for _ = 1, 16 do
        local page = M.list({filter = {workspace = who.workspace}, cursor = cursor})
        if not page.ok then return page end
        local value = page.value :: protocol.ListPage
        for _, row in ipairs(value.items) do
            if row.lifecycle ~= "closed" and (row.activity == "blocked" or row.activity == "stalled") then count = count + 1 end
        end
        cursor = value.next
        if not cursor then return succeed({count = count}) end
    end
    return unavailable("session summary exceeds the display page limit", nil)
end

return M
