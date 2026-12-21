-- MIT. Stands in for the window facades: it reports the session it was asked
-- to resume, the text it was asked to type, or the agent activity reported,
-- to the test listening under its name.
local process = require("process")
local sql = require("sql")
local function report(topic: string, value: {[string]: unknown})
    local listener = process.registry.lookup("bee.test.resume_probe")
    if listener then process.send(tostring(listener), topic, value) end
end
local function handle(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    report("bee.test.resumed", {session = body.session})
    return {ok = true, value = {session = body.session}}
end
local function handle_started(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    report("bee.test.resumed", {session = body.session, started = true})
    return {ok = true, value = {session = body.session, started = true}}
end
local function handle_already_running(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    report("bee.test.resumed", {session = body.session, started = false})
    return {ok = true, value = {session = body.session, started = false}}
end
local function type_text(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    report("bee.test.typed", {session = body.session, text = body.text})
    return {ok = true, value = {typed = true}}
end
local function type_write_db(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    local db, open_error = sql.get("bee:db")
    if not db then return {ok = false, error = {code = "UNAVAILABLE", message = tostring(open_error)}} end
    local tx, begin_error = db:begin({isolation = sql.isolation.SERIALIZABLE})
    local write_ok = false
    local write_error = begin_error
    if tx then
        local _, exec_error = tx:execute("UPDATE bee_thread_owner SET singleton = singleton WHERE singleton = 1")
        if exec_error then
            write_error = exec_error
            tx:rollback()
        else
            local committed, commit_error = tx:commit()
            if commit_error or committed ~= true then
                write_error = commit_error or "commit failed"
                tx:rollback()
            else
                write_ok = true
            end
        end
    end
    db:release()
    report("bee.test.typed", {session = body.session, text = body.text, write_ok = write_ok, write_error = write_error and tostring(write_error) or nil})
    if not write_ok then return {ok = false, error = {code = "BUSY", message = tostring(write_error)}} end
    return {ok = true, value = {typed = true}}
end
local function type_fail(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    local msg = type(body.text) == "string" and body.text:find("long-error", 1, true) and string.rep("x", 4200) or "terminal unavailable"
    report("bee.test.typed", {session = body.session, text = body.text, failed = true})
    return {ok = false, error = {code = "UNAVAILABLE", message = msg}}
end
local function activity(request: unknown): {[string]: unknown}
    local body = request :: {[string]: unknown}
    report("bee.test.activity", {session = body.session, state = body.state})
    return {ok = true, value = {}}
end
return {handle = handle, handle_started = handle_started, handle_already_running = handle_already_running,
    type_text = type_text, type_write_db = type_write_db, type_fail = type_fail, activity = activity}
