-- MIT. Agy's hook stdin as the Bee hook payload. Tool gates map to tool
-- fields; a turn's prompt and answer come from the conversation transcript,
-- which the session's placement reads only under the hook_files directory
-- the Agy descriptor declares in that session's own HOME.
local test = require("test")
local registry = require("registry")
local fs = require("fs")
local funcs = require("funcs")
local security = require("security")
local json = require("json")
local bounds = require("bounds")
local store = require("store")
local spec_fixture = require("spec_fixture")
local placement_types = require("placement_types")
local homes = require("homes")
local accounts = require("accounts")
local native_fixture = require("native_fixture")
local READER = "bee.driver.agy.hooks:input"
local BRAIN = ".gemini/antigravity-cli/brain"
local TRANSCRIPT = ".system_generated/logs/transcript_full.jsonl"
type Object = {[string]: unknown}
type Session = {attempt_id: string, home: string, base: string}

local function fixture(path: string): string
    local volume = assert(fs.get("bee.tests.driver:fixtures"))
    return assert(volume:readfile(path))
end

-- session records an Agy attempt with a retained private HOME, signed in
-- through account when it names one.
local function session(binding_ref: string?, account: string?): Session
    local session_ref = native_fixture.fresh("agy-session")
    local request = native_fixture.launch({"sh", "-c", "true"}, "direct_process")
    request.binding_ref = binding_ref or "bee.drivers.agy.binding:binding"
    request.session_ref = session_ref
    request.account_ref = account
    local declared = assert(bounds.object(request.launch))
    declared.home_ref = "session"
    local resources = assert(bounds.array(request.resources))
    resources[#resources + 1] = {name = "session", root_ref = native_fixture.ROOT, subpath = "", access = "write", purpose = "session"}
    request.resources = resources
    local db = assert(store.open())
    local decoded = spec_fixture.spec(request)
    local delivery: placement_types.ConfigurationDelivery = {arguments = {}, files = {}}
    decoded.delivery = delivery
    native_fixture.intend_materialization(db, decoded)
    db:release()
    local base = assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, session_ref)))) .. "/home"
    return {attempt_id = tostring(request.attempt_id), home = assert(homes.os_path(base)), base = base}
end

-- write puts content at a path relative to the session's HOME.
local function write(owner: Session, relative: string, content: string)
    local volume = assert(homes.private_volume())
    local path = owner.base
    for part in relative:match("^(.*)/[^/]+$"):gmatch("[^/]+") do
        path = path .. "/" .. part
        if not volume:exists(path) then assert(volume:mkdir(path)) end
    end
    assert(volume:writefile(owner.base .. "/" .. relative, content))
end

-- conversation writes a transcript where Agy keeps it and returns the hook
-- fields that locate it.
local function conversation(owner: Session, id: string, content: string): Object
    local relative = BRAIN .. "/" .. id
    write(owner, relative .. "/" .. TRANSCRIPT, content)
    local artifact = owner.home .. "/" .. relative
    return {conversationId = id, artifactDirectoryPath = artifact, transcriptPath = artifact .. "/" .. TRANSCRIPT}
end

-- hook_reader calls as the hook endpoint does for a hook of one attempt.
local function hook_reader(attempt_id: string): funcs.Executor
    local lent = assert(security.policy("bee.gateway.security:hook_reader_policy"))
    return assert(assert(funcs.new():with_context({["bee.gateway.binding"] = {attempt_id = attempt_id}})):with_scope(security.new_scope({lent})))
end

local function read(owner: Session, event: string, hook: Object): Object
    local reply, err = hook_reader(owner.attempt_id):call(READER, {event = event, body = assert(json.encode(hook)), attempt_id = owner.attempt_id})
    if err then error(tostring(err)) end
    return assert(bounds.object(reply))
end

local function with(fields: Object, extra: Object): Object
    local result: Object = {}
    for key, value in pairs(fields) do result[key] = value end
    for key, value in pairs(extra) do result[key] = value end
    return result
end

local function captured(path: string, located: Object): Object
    return with(assert(bounds.object(json.decode(fixture(path)))), located)
end

local function payload_of(reply: Object): Object
    return assert(bounds.object(reply.payload), tostring(reply.error))
end

local function refused(reply: Object): string
    return tostring(reply.error)
end

local function define_tests()
    test.describe("Agy hook input", function()
        test.it("maps permission and tool gates to tool fields and refuses an unidentified call", function()
            local owner = session()
            local gate = assert(bounds.object(json.decode(fixture("agy/hooks-1.4.12/09-PreToolUse.json"))))
            local conversation = "ee6a08a2-71ef-462b-99a2-81fa84aa835e"
            local permission = payload_of(read(owner, "PermissionRequest", gate))
            test.eq(permission.session_id, conversation)
            test.eq(permission.tool_name, "run_command")
            test.eq((assert(bounds.object(permission.tool_input))).CommandLine, "printf hello")
            test.eq(permission.hook_event_name, "PermissionRequest")
            test.is_nil(permission.tool_call_id)
            test.eq(payload_of(read(owner, "PreToolUse", gate)).tool_call_id, "5")
            test.not_nil(read(owner, "PreToolUse", with(gate, {stepIdx = -1})).error)
            test.not_nil(read(owner, "PreToolUse", with(gate, {toolCall = {name = "../x", args = {}}})).error)
            test.not_nil(read(owner, "PreToolUse", with(gate, {conversationId = ".hidden"})).error)
        end)

        test.it("keeps of a captured status report only its state, its pending confirmation and its conversation", function()
            local owner = session()
            local id = "1273418d-a703-4477-ab3a-aece324fa724"
            local cases = {
                {file = "authenticating", state = "authenticating"},
                {file = "initializing", state = "initializing"},
                {file = "idle-start", state = "idle"},
                {file = "idle-resumed", state = "idle", conversation = id},
                {file = "working", state = "working", conversation = id},
                {file = "permission", state = "tool_use", conversation = id, pending = true},
                {file = "question", state = "tool_use", conversation = id},
            }
            for _, case in ipairs(cases) do
                local hook = assert(bounds.object(json.decode(fixture("agy/status-1.6.4/" .. case.file .. ".json"))))
                local reply = read(owner, "Status", hook)
                local payload = payload_of(reply)
                test.eq(payload.hook_event_name, "Status")
                test.eq(payload.agent_state, case.state, case.file)
                test.eq(payload.tool_confirmation_pending, case.pending == true, case.file)
                test.eq(payload.session_id, case.conversation, case.file)
                for name in pairs(payload) do
                    test.is_true(name == "hook_event_name" or name == "agent_state" or name == "tool_confirmation_pending" or name == "session_id", name)
                end
                test.is_nil((assert(json.encode(reply))):find("sentinel-email", 1, true), case.file)
            end
            for _, bad in ipairs({{email = "sentinel-email@example.invalid"}, {agent_state = "sentinel-email@example.invalid"}}) do
                local reply = read(owner, "Status", bad)
                test.is_nil(reply.payload)
                test.is_nil((refused(reply):find("sentinel", 1, true)))
            end
        end)

        test.it("reads the captured prompt and answer and refuses an unrelated file", function()
            local owner = session()
            local located = conversation(owner, "ef06ab43-51b5-4911-8a6f-f4700e9a3193", fixture("agy/hooks-1/transcript.jsonl"))
            local prompt = payload_of(read(owner, "UserPromptSubmit", captured("agy/hooks-1/PreInvocation.json", located)))
            test.eq(prompt.prompt, "Fixture prompt.")
            test.eq(prompt.session_id, located.conversationId)
            local stop = payload_of(read(owner, "Stop", captured("agy/hooks-1/Stop.json", located)))
            test.eq(stop.last_assistant_message, "Fixture answer.")
            test.is_true(read(owner, "UserPromptSubmit", with(captured("agy/hooks-1/PreInvocation.json", located), {invocationNum = 1})).skip == true)
            local unrelated = with(captured("agy/hooks-1/Stop.json", located), {transcriptPath = tostring(located.artifactDirectoryPath) .. "/auth.json"})
            test.not_nil(read(owner, "Stop", unrelated).error)
        end)

        test.it("refuses a transcript outside the session's own declared directory", function()
            local owner, other = session(), session()
            local prompt = '{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","content":"p"}\n'
                .. '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"a"}\n'
            local foreign = conversation(other, "conversation-1", prompt)
            local answer = read(owner, "Stop", with(foreign, {fullyIdle = true, error = ""}))
            test.is_true(refused(answer):find("outside the attempt's HOME", 1, true) ~= nil, refused(answer))
            write(owner, "notes/conversation-1/" .. TRANSCRIPT, prompt)
            local artifact = owner.home .. "/notes/conversation-1"
            local undeclared = read(owner, "Stop", {conversationId = "conversation-1", artifactDirectoryPath = artifact,
                transcriptPath = artifact .. "/" .. TRANSCRIPT, fullyIdle = true, error = ""})
            test.is_true(refused(undeclared):find("outside the hook files", 1, true) ~= nil, refused(undeclared))
            local linked = conversation(owner, "linked", prompt)
            native_fixture.shell("ln -sf /etc/hostname '" .. tostring(linked.transcriptPath) .. "'")
            test.not_nil(read(owner, "Stop", with(linked, {fullyIdle = true, error = ""})).error, "a link out of the placement root is not followed")
            local lent = conversation(owner, "lent", prompt)
            native_fixture.shell("ln -sf '" .. tostring(foreign.transcriptPath) .. "' '" .. tostring(lent.transcriptPath) .. "'")
            test.not_nil(read(owner, "Stop", with(lent, {fullyIdle = true, error = ""})).error, "a file link into another session's HOME is not followed")
            native_fixture.shell("ln -s '" .. other.home .. "/" .. BRAIN .. "/conversation-1' '" .. owner.home .. "/" .. BRAIN .. "/borrowed'")
            local borrowed = owner.home .. "/" .. BRAIN .. "/borrowed"
            test.not_nil(read(owner, "Stop", {conversationId = "borrowed", artifactDirectoryPath = borrowed,
                transcriptPath = borrowed .. "/" .. TRANSCRIPT, fullyIdle = true, error = ""}).error, "a directory link into another session's HOME is not followed")
            local own = conversation(owner, "conversation-1", prompt)
            test.eq(payload_of(read(owner, "Stop", with(own, {fullyIdle = true, error = ""}))).last_assistant_message, "a")
        end)

        test.it("reads the prompt and answer of a session attached to an account's shared provider directory", function()
            local account = "hook-" .. native_fixture.fresh("account"):sub(-12):gsub("[^a-z0-9]", "0")
            local volume = assert(fs.get(accounts.ACCOUNT_HOMES))
            local relative = "/agy/" .. account .. "/" .. BRAIN .. "/conversation-1/" .. TRANSCRIPT
            local path = ""
            for part in relative:match("^(.*)/[^/]+$"):gmatch("[^/]+") do
                path = path .. "/" .. part
                if not volume:exists(path) then assert(volume:mkdir(path)) end
            end
            assert(volume:writefile("/agy/" .. account .. "/" .. accounts.AGY_CLI_DIR .. "/antigravity-oauth-token", "fixture"))
            assert(volume:writefile(relative, '{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","content":"p"}\n'
                .. '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"a"}\n'))
            local owner = session(nil, account)
            local artifact = owner.home .. "/" .. BRAIN .. "/conversation-1"
            local located = {conversationId = "conversation-1", artifactDirectoryPath = artifact, transcriptPath = artifact .. "/" .. TRANSCRIPT}
            local prompt = read(owner, "UserPromptSubmit", with(located, {invocationNum = 0, initialNumSteps = 1}))
            local stop = read(owner, "Stop", with(located, {fullyIdle = true, error = ""}))
            homes.remove_tree(volume, "/agy/" .. account)
            test.eq(payload_of(prompt).prompt, "p")
            test.eq(payload_of(stop).last_assistant_message, "a")
        end)

        test.it("reads only what a host account shares, never the machine's other conversations", function()
            local account = "host-" .. native_fixture.fresh("account"):sub(-12):gsub("[^a-z0-9]", "0")
            local root = native_fixture.shell("pwd"):gsub("\n$", "")
            local cli = root .. "/.agy-profiles/" .. account .. "/" .. accounts.AGY_CLI_DIR
            local machine = root .. "/" .. BRAIN .. "/" .. account
            native_fixture.shell("mkdir -p '" .. cli .. "/brain' '" .. machine .. "/.system_generated/logs' && printf fixture > '" .. cli .. "/antigravity-oauth-token'")
            native_fixture.shell("mkdir -p '" .. (machine .. "/" .. TRANSCRIPT):match("^(.*)/[^/]+$") .. "'")
            native_fixture.shell("printf '%s\n%s\n' '{\"step_index\":0,\"type\":\"USER_INPUT\",\"source\":\"USER_EXPLICIT\",\"status\":\"DONE\",\"content\":\"p\"}' '{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"a\"}' > '" .. machine .. "/" .. TRANSCRIPT .. "'")
            local original = assert(registry.get(accounts.USER_HOME_ENV))
            local changed = assert(registry.get(accounts.USER_HOME_ENV))
            changed.data = {storage = "bee.tests.placement.native:sentinel_storage", variable = "BEE_TEST_USER_HOME", default = root, readonly = true}
            local changes = registry.snapshot():changes()
            changes:update(changed)
            assert(changes:apply())
            local owner = session(nil, account)
            local function answer(artifact: string): Object
                return read(owner, "Stop", {conversationId = account, artifactDirectoryPath = artifact, transcriptPath = artifact .. "/" .. TRANSCRIPT, fullyIdle = true, error = ""})
            end
            local foreign, named = answer(machine), answer(owner.home .. "/" .. BRAIN .. "/" .. account)
            -- A person may let the account share the machine's conversations.
            native_fixture.shell("rmdir '" .. cli .. "/brain' && ln -s '" .. root .. "/" .. BRAIN .. "' '" .. cli .. "/brain'")
            local shared = answer(machine)
            local restore = registry.snapshot():changes()
            restore:update(native_fixture.registry_input(original))
            assert(restore:apply())
            native_fixture.shell("rm -rf '" .. root .. "/.agy-profiles/" .. account .. "' '" .. machine .. "'")
            test.not_nil(foreign.error)
            test.not_nil(named.error)
            test.eq(payload_of(shared).last_assistant_message, "a")
        end)

        test.it("refuses an incomplete transcript and an active provider", function()
            local owner = session()
            local prompt = '{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","content":"Fixture prompt."}\n'
            for index, content in ipairs({prompt, prompt .. '{"step_index":1,"type":"PLANNER_RESPONSE","status":"ACTIVE","content":"unfinished"}\n', "{broken"}) do
                local located = conversation(owner, "incomplete-" .. tostring(index), content)
                test.not_nil(read(owner, "Stop", with(located, {fullyIdle = true, error = ""})).error)
            end
            local located = conversation(owner, "complete", prompt .. '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"done"}\n')
            test.eq(payload_of(read(owner, "Stop", with(located, {fullyIdle = true, error = ""}))).last_assistant_message, "done")
            test.not_nil(read(owner, "Stop", with(located, {fullyIdle = false})).error)
            test.not_nil(read(owner, "Stop", with(located, {fullyIdle = false, error = "quota"})).error)
        end)

        test.it("reports a turn the provider ended with an error as a stop failure with its reason", function()
            local owner = session()
            local located = conversation(owner, "failed", '{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","content":"Fixture prompt."}\n')
            local reason = "generating and executing: transport error (ResourceExhausted, HTTP 429): Individual quota reached."
            local failed = payload_of(read(owner, "Stop", with(located, {fullyIdle = true, terminationReason = "ERROR", error = reason})))
            test.eq(failed.hook_event_name, "StopFailure")
            test.eq(failed.session_id, "failed")
            test.eq(failed.error_details, reason)
            test.is_nil(failed.last_assistant_message)
        end)

        test.it("reads the current turn from the end of a long resumed conversation", function()
            local owner = session()
            local filler = '{"step_index":%d,"source":"MODEL","type":"GENERIC","status":"DONE","content":"' .. string.rep("x", 50000) .. '"}\n'
            local lines: {string} = {}
            for index = 0, 799 do lines[#lines + 1] = string.format(filler, index) end
            lines[#lines + 1] = '{"step_index":800,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\nwe back\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>\\nlocal time\\n</ADDITIONAL_METADATA>"}\n'
            lines[#lines + 1] = '{"step_index":801,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"ephemeral"}\n'
            local content = table.concat(lines)
            test.is_true(#content > 33554432, "the transcript exceeds one turn's bound")
            local located = conversation(owner, "conversation-1", content)
            local prompt = payload_of(read(owner, "UserPromptSubmit", with(located, {invocationNum = 0, initialNumSteps = 802})))
            test.eq(prompt.prompt, "we back")
            test.eq(prompt.prompt_id, "800")
            local answered = conversation(owner, "conversation-1", content .. '{"step_index":802,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Welcome back."}\n')
            local stop = payload_of(read(owner, "Stop", with(answered, {fullyIdle = true, error = ""})))
            test.eq(stop.last_assistant_message, "Welcome back.")
            test.eq(stop.prompt_id, "800")
        end)

        test.it("reads a prompt up to the 64 KiB a session hook prompt carries and refuses a larger one", function()
            local owner = session()
            local function transcript(prompt: string): string
                return assert(json.encode({step_index = 0, source = "USER_EXPLICIT", type = "USER_INPUT", status = "DONE",
                    content = "<USER_REQUEST>\n" .. prompt .. "\n</USER_REQUEST>"})) .. "\n"
            end
            local row = '\t{"level":"info","msg":"a \\"quoted\\" log line"}\n'
            local large = string.rep(row, 65536 // #row)
            large = large .. string.rep("x", 65536 - #large)
            local located = conversation(owner, "conversation-large", transcript(large))
            test.eq(payload_of(read(owner, "UserPromptSubmit", with(located, {invocationNum = 0, initialNumSteps = 1}))).prompt, large)
            local oversized = conversation(owner, "conversation-oversized", transcript(large .. "x"))
            test.contains(refused(read(owner, "UserPromptSubmit", with(oversized, {invocationNum = 0, initialNumSteps = 1}))), "exceeds its bound")
        end)
        test.it("holds no prompt for an invocation after the model answered the latest prompt", function()
            local owner = session()
            local located = conversation(owner, "conversation-1", table.concat({
                '{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Fixture prompt."}\n',
                '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Started."}\n',
                '{"step_index":2,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"background command finished"}\n'}))
            test.is_true(read(owner, "UserPromptSubmit", with(located, {invocationNum = 0, initialNumSteps = 3})).skip == true)
        end)

        test.it("reads a hook file under a third-party driver's declared directory", function()
            local owner = session("bee.tests.placement.native:third_party_cli")
            write(owner, ".outside/logs/turn.json", "{}")
            write(owner, ".outside/private.json", "{}")
            local reader = hook_reader(owner.attempt_id)
            local function hook_file(relative: string): Object
                local reply, err = reader:call("bee.placement.native.binding:hook_file",
                    {attempt_id = owner.attempt_id, path = owner.home .. "/" .. relative, offset = 0, length = 16})
                if err then error(tostring(err)) end
                return assert(bounds.object(reply))
            end
            local declared = hook_file(".outside/logs/turn.json")
            test.is_true(declared.ok == true, tostring(declared.error and bounds.object(declared.error) and (bounds.object(declared.error) or {}).message))
            test.eq((bounds.object(declared.value) or {}).data, "{}")
            test.is_false(hook_file(".outside/private.json").ok == true)
        end)

        test.it("refuses a hook file read by anyone but the attempt's own hook reader", function()
            local owner, other = session(), session()
            local located = conversation(owner, "conversation-1", "{}")
            local request = {attempt_id = owner.attempt_id, path = located.transcriptPath, offset = 0, length = 2}
            local function refusal(caller: funcs.Executor): string
                local reply, err = caller:call("bee.placement.native.binding:hook_file", request)
                if err then return "DENIED" end
                local answer = assert(bounds.object(reply))
                test.is_false(answer.ok == true)
                return tostring((bounds.object(answer.error) or {}).code)
            end
            local unlent = assert(assert(funcs.new():with_context({["bee.gateway.binding"] = {attempt_id = owner.attempt_id}})):with_scope(security.new_scope({
                assert(security.policy("bee.driver.agy.hooks:transcript_read"))})))
            test.eq(refusal(unlent), "DENIED")
            test.eq(refusal(hook_reader(other.attempt_id)), "DENIED")
            local reply = assert(bounds.object((hook_reader(owner.attempt_id):call("bee.placement.native.binding:hook_file", request))))
            test.eq((assert(bounds.object(reply.value))).data, "{}")
        end)

        test.it("reads a captured resumed turn of Antigravity 1.4.12", function()
            local owner = session()
            local located = conversation(owner, "ee6a08a2-71ef-462b-99a2-81fa84aa835e", fixture("agy/hooks-1.4.12/transcript_full.jsonl"))
            local prompt = payload_of(read(owner, "UserPromptSubmit", captured("agy/hooks-1.4.12/10-PreInvocation.json", located)))
            test.eq(prompt.prompt, "Read a.txt, then reply with its content.")
            test.eq(prompt.prompt_id, "6")
            local stop = payload_of(read(owner, "Stop", captured("agy/hooks-1.4.12/16-Stop.json", located)))
            test.eq(stop.last_assistant_message, "alpha")
            test.eq(stop.prompt_id, "6")
        end)

        test.it("skips trailing empty PLANNER_RESPONSE records when reading Stop answer", function()
            local owner = session()
            local located = conversation(owner, "conversation-empty-planner", table.concat({
                '{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\nFix it\\n</USER_REQUEST>"}\n',
                '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Fixed cleanly."}\n',
                '{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":""}\n',
            }))
            local stop = payload_of(read(owner, "Stop", with(located, {fullyIdle = true})))
            test.eq(stop.last_assistant_message, "Fixed cleanly.")
            test.eq(stop.prompt_id, "0")
        end)
    end)
end
return {run = native_fixture.suite(define_tests)}
