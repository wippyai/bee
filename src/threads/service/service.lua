-- MIT. The Threads service: one process per node that owns what must outlive
-- a call.
--
-- Incarnation: at start it advances the store's owner incarnation, which every
-- claim and subscription carries; a claim or subscription of an earlier
-- incarnation is fenced out.
--
-- Commits: it follows the records the store commits (the store's change
-- capture). Each commit settles the one-shot notices that watch its thread,
-- so a notice is delivered whoever committed the ending record, and is then
-- announced on the event bus for the waits blocked on that thread. A notice
-- delivered is a record on its watcher's thread and is announced the same way.
local process = require("process")
local sql = require("sql")
local channel = require("channel")
local system = require("system")
local env = require("env")
local logger = require("logger")
local eventbus = require("events")
local cdc = require("cdc")
local database = require("database")
local owner = require("owner")
local notices = require("notices")
local commits = require("commits")
local worker = require("worker")
local alias_retirements = require("alias_retirements")
local seam = require("seam")
local recovery = require("recovery")
local cancellation = require("cancellation")

local CHANGES = "bee:changes"
local NAME = "bee.threads"

-- changes opens the capture of records committed to thread stores.
local function changes()
    local stream, err = cdc.stream(CHANGES, {tables = {"bee_thread_records", "bee_thread_app_alias_retirements"}, ops = {"insert", "update"}})
    if not stream then error("capture thread commits: " .. tostring(err)) end
    return stream
end

local function with_store(action: (sql.DB) -> ())
    recovery.with_store(function(): (any, string?) return database.open() end, action)
end

local function retire_aliases()
    with_store(function(db: sql.DB)
        local err = alias_retirements.drain(db)
        if err then logger:error("Application alias retirement pending", {error = err}) end
    end)
end

local function settle(thread_id: string?)
    with_store(function(db: sql.DB)
        local err = notices.fire(db, thread_id)
        if err then logger:warn("Threads notices not settled", {thread = thread_id, error = err}) end
    end)
end

local store = {
    open = function(): (any, string?) return database.open() end,
    fire = function(db: any, thread_id: string): string? return notices.fire(db, thread_id) end,
    announce = function(thread_id: string, sequence: number): nil
        assert(eventbus.send(commits.system(thread_id), commits.KIND, thread_id, {sequence = sequence}))
        return nil
    end,
}

-- idle keeps a client's Threads service without serving: a client keeps no
-- thread store of its own.
local idle = worker.idle

local function run(active: () -> boolean, stopped: channel.Channel<boolean>)
    local node = assert(system.node.id())
    local registered, register_error = process.registry.register(NAME)
    if not registered then error("register threads service: " .. tostring(register_error)) end
    local db, open_error = database.open()
    if not db then error(open_error) end
    local incarnation, establish_error = owner.establish(db)
    db:release()
    if not incarnation then error(establish_error) end
    local capture = changes()
    local committed = capture:channel()
    local function serve()
        if not recovery.recover(active, store) then return end
        retire_aliases()
        logger:info("Threads ready", {node = node, incarnation = incarnation})
        while active() do
            local selected = channel.select({stopped:case_receive(), committed:case_receive()})
            if selected.channel == stopped then
                return
            elseif selected.channel == committed then
                seam.hold("bee.threads.service.committed")
                if not selected.ok then
                    if not active() then return end
                    capture:close()
                    seam.hold("bee.threads.service.capture_closed")
                    capture = changes()
                    committed = capture:channel()
                    if not recovery.recover(active, store) then return end
                    retire_aliases()
                else
                    if selected.value.table == "bee_thread_app_alias_retirements" then retire_aliases() end
                    local after: unknown = selected.value.after
                    if selected.value.table == "bee_thread_records" and selected.value.op == "insert" and type(after) == "table" and type(after.thread_id) == "string" then
                        settle(after.thread_id)
                        eventbus.send(commits.system(after.thread_id), commits.KIND, after.thread_id, {sequence = after.sequence})
                    end
                end
            end
        end
    end
    local handled, problem = pcall(serve)
    capture:close()
    if not handled then error(problem) end
end

local function main()
    if env.get("bee:role") == "client" then return idle() end
    local lifecycle = assert(process.events())
    local active, stopped = cancellation.follow(lifecycle)
    local handled, problem = pcall(run, active, stopped)
    lifecycle:close()
    if not handled then error(problem) end
end

return {main = main}
