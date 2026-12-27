-- MIT. Agent application checkpoint data is bounded identity, and checkpoint
-- acknowledgements are accepted only from the authenticated broker request.
local test = require("test")
local bounds = require("bounds")
local recovery = require("recovery")
local restore_view = require("restore_view")
local json = require("json")
local tty = require("tty")
local appearance = require("appearance")

local SAVED: recovery.Saved = {definition_ref = "host:codex",
    origin_request_id = "origin", previous_attempt_id = "attempt:origin", thread_id = "thread:codex"}

local function define_tests()
    test.describe("Agent application recovery", function()
        test.it("round trips exactly the four durable identity fields", function()
            local encoded, encode_error = recovery.encode(SAVED)
            if not encoded then error(tostring(encode_error)) end
            local decoded, decode_error = recovery.decode(json.decode(encoded))
            if not decoded then error(tostring(decode_error)) end
            test.eq(decoded.definition_ref, SAVED.definition_ref)
            test.eq(decoded.origin_request_id, SAVED.origin_request_id)
            test.eq(decoded.previous_attempt_id, SAVED.previous_attempt_id)
            test.eq(decoded.thread_id, SAVED.thread_id)
            for key in pairs(assert(bounds.object(decoded))) do
                test.is_true(key == "definition_ref" or key == "origin_request_id"
                    or key == "previous_attempt_id" or key == "thread_id", "unexpected checkpoint field")
            end
        end)

        test.it("keeps the selected profile and refuses a malformed one", function()
            local selected: {[string]: unknown} = {}
            for key, value in pairs(assert(bounds.object(SAVED))) do selected[key] = value end
            selected.saved_profile_id = "profile:work"
            local restored = assert(recovery.decode(json.decode(assert(recovery.encode(assert(recovery.decode(selected)))))))
            test.eq(restored.saved_profile_id, "profile:work")
            selected.saved_profile_id = 3
            test.is_nil(recovery.decode(selected))
        end)

        test.it("refuses malformed or authority bearing checkpoint data", function()
            local malformed: {[string]: unknown} = {}
            for key, value in pairs(assert(bounds.object(SAVED))) do malformed[key] = value end
            malformed.thread_id = ""
            test.is_nil(recovery.decode(malformed))
            malformed.thread_id = SAVED.thread_id
            malformed.grant_ref = "secret-grant"
            test.is_nil(recovery.decode(malformed))
        end)

        test.it("requires the broker and exact request for checkpoint acknowledgement", function()
            local launch = {broker_pid = "broker"}
            test.is_false(recovery.acknowledged(launch, "other", {version = 1, request_id = "request", error_code = "", error = ""}, "request"))
            test.is_false(recovery.acknowledged(launch, "broker", {version = 1, request_id = "stale", error_code = "", error = ""}, "request"))
            test.is_false(recovery.acknowledged(launch, "broker", {version = 1, request_id = "request", error_code = "denied", error = "refused"}, "request"))
            test.is_true(recovery.acknowledged(launch, "broker", {version = 1, request_id = "request", error_code = "", error = ""}, "request"))
        end)

        test.it("renders a refused restore with its reason and the way to a new session", function()
            local frame = restore_view.refused(120, 12, appearance.defaults(), "its earlier agent process may still be running on this machine")
            local rows = table.concat(frame.rows)
            test.is_true(rows:find("Recovery admission refused: its earlier agent process may still be running on this machine", 1, true) ~= nil)
            test.is_true(rows:find("Close this session in Agents to start a new one", 1, true) ~= nil)
        end)
        test.it("shows a long launch error in full, wrapped to the window", function()
            local reason = "Managed window admission: UNAVAILABLE: the Docker profile names an image this machine cannot pull; sign in to its registry or choose another image in the profile, then start the agent again"
            for _, width in ipairs({60, 80, 120}) do
                for _, frame in ipairs({restore_view.draw(width, 20, appearance.defaults(), reason, "Agent launch failed", "Esc closes"),
                    restore_view.refused(width, 20, appearance.defaults(), reason)}) do
                    local text = tty.text.plain(table.concat(frame.rows, " ")):gsub("%s+", " ")
                    test.contains(text, reason)
                    test.contains(text, "Esc")
                    test.is_nil((text:find("…", 1, true)))
                end
            end
        end)
        test.it("asks the person whether an agent Bee cannot see still runs", function()
            local rows = table.concat(restore_view.refused(120, 12, appearance.defaults(), "held", "agent").rows)
            test.is_true(rows:find("Bee cannot tell whether this agent still runs.", 1, true) ~= nil)
            test.is_true(rows:find("Press C once it is gone to continue this session.", 1, true) ~= nil)
        end)
        test.it("offers to end what an ended agent left running", function()
            local rows = table.concat(restore_view.refused(120, 12, appearance.defaults(), "held", "leftovers").rows)
            test.contains(rows, "The agent ended, but processes it started still run in this session.")
            test.contains(rows, "Press C to end them and continue this session.")
        end)
        test.it("says when they cannot be ended and lets the person knowingly leave them", function()
            local rows = table.concat(restore_view.refused(120, 12, appearance.defaults(), "stuck", "stuck").rows)
            test.contains(rows, "Bee could not end the processes this agent left. They may keep running")
            test.contains(rows, "Press C to leave them running and continue this session.")
        end)
        test.it("renders a login notice with the provider command and a way to continue", function()
            local frame = restore_view.login(80, 12, appearance.defaults(),
                {code = "LOGIN_REQUIRED", provider = "codex", command = "codex login"})
            local rows = table.concat(frame.rows)
            test.is_true(rows:find("Codex login needed", 1, true) ~= nil)
            test.is_true(rows:find("codex login", 1, true) ~= nil)
            test.is_true(rows:find("Enter opens Codex", 1, true) ~= nil)
            test.is_true(rows:find("Esc closes", 1, true) ~= nil)
        end)
    end)
end

return test.run_cases(define_tests)
