-- MIT. The event that announces a commit on a thread, sent by the Threads service
-- for live and recovered records. A wait subscribes to the threads it waits on.
local channel = require("channel")
local time = require("time")
local events = require("events")
local M = {}
M.KIND = "committed"
M.MAX_WAIT_MS = 60000
M.BUDGET_MARGIN_MS = 1000
function M.system(thread_id: string): string
    return "bee.threads/" .. thread_id
end
-- The smallest of the request, the 60 s ceiling and the transport budget minus a margin.
function M.effective_wait(wait_ms: integer, budget_ms: integer?): integer
    local effective = math.min(wait_ms, M.MAX_WAIT_MS)
    if budget_ms then effective = math.min(effective, math.max(0, budget_ms - M.BUDGET_MARGIN_MS)) end
    return math.floor(effective)
end
local function now_ms(): integer
    return math.floor(time.now():unix_nano() / 1000000)
end
-- Runs a wait and releases what was recorded for it, however it ends.
function M.holding<T>(release: () -> (), wait: () -> T): T
    local ran, outcome = pcall(wait)
    release()
    if not ran then error(outcome, 0) end
    return outcome
end

-- await subscribes, then runs check until pending reports false: at once, after
-- each commit and at the deadline. An event is a hint and check decides; a failed
-- subscription is returned through failed.
function M.await<T>(thread_ids: {string}, wait_ms: integer, pending: (T) -> boolean, check: (boolean) -> T,
    failed: (string) -> T): T
    local deadline_at = now_ms() + wait_ms
    local subscriptions = {}
    local function close()
        for _, subscription in ipairs(subscriptions) do subscription:close() end
    end
    for _, thread_id in ipairs(thread_ids) do
        local subscription, subscribe_err = events.subscribe(M.system(thread_id), M.KIND)
        if not subscription then
            close()
            return failed("subscribe to commits: " .. tostring(subscribe_err))
        end
        subscriptions[#subscriptions + 1] = subscription
    end
    local outcome = check(false)
    while pending(outcome) do
        local remaining = deadline_at - now_ms()
        if remaining <= 0 then
            outcome = check(true)
            break
        end
        local timer = time.after(tostring(remaining) .. "ms")
        local selected_cases = {timer:case_receive()}
        for _, subscription in ipairs(subscriptions) do selected_cases[#selected_cases + 1] = subscription:channel():case_receive() end
        local selected = channel.select(selected_cases)
        if selected.channel ~= timer then
            if not selected.ok then
                outcome = failed("commit subscription closed")
                break
            end
            outcome = check(false)
        end
    end
    close()
    return outcome
end
return M
