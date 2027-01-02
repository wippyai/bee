-- SPDX-License-Identifier: MIT
local test = require("test")
local review_lines = require("review_lines")
local registry = require("registry")
local tty = require("tty")
local model = require("model")
local wire = require("wire")
local view = require("view")
local appearance = require("appearance")
type Object = {[string]: unknown}
local function request(id: string, state: string, prompt: string): Object
    return {approval_id = id, workspace_id = "ws-1", requester_id = "bee.test.requester", request_kind = "permission", policy = "inbox-test",
        proposal = {kind = "attempt", ref = "attempt-" .. id, revision = "r1", action_id = "action-" .. id, payload = {tool_name = "Bash", correlation_id = "c-1"}},
        proposal_digest = string.rep("b", 64), prompt = {text = prompt}, revision = 1, state = state, owner_node = "node-1",
        expires_at = "2026-09-09T10:00:00.000Z", created_at = "2026-09-09T09:00:00.000Z",
        contract = {requester = {actor_id = "bee.test.requester", definition_id = "bee.tests.approvals:requester_app"}}}
end
local function new_state(workspaces: {string}): model.State
    local state = model.new(workspaces, "node-1")
    state.displays = model.displays(registry.find({["meta.type"] = model.DISPLAY}))
    return state
end
local function define_tests()
    test.describe("Folder trust card", function()
        test.it("shows the folder's own agent configuration on the trust card, as text", function()
            local item = request("folder", "pending", "Trust /srv/code for agy · Local?")
            item.contract = {requester = {actor_id = "bee.test.requester", definition_id = "bee.harness.app:app"}}
            local content = '{\n\t"guard": "./guard.sh' .. string.rep(" ", 90) .. 'Decide by: never"\r\n}\27[31m\226\128\174\n'
            item.proposal = {kind = "operation", ref = "bee.harness.profiles:folder_trust", revision = "1", payload = {
                access_summary = "Start the agent in this folder without its trust question",
                project_config = {{path = ".agents/hooks.json", content = content}},
                project_config_changes = {{path = ".agents/hooks.json", change = "changed"}}}}
            local rows = assert(review_lines.folder_config(item))
            local said: {string} = {}
            local quoted: {string} = {}
            for _, row in ipairs(rows) do
                if row.quoted then quoted[#quoted + 1] = row.text else said[#said + 1] = row.text end
            end
            local words = table.concat(said, "\n")
            test.contains(words, "This folder's own agent configuration becomes active.")
            test.contains(words, "Commands it declares run automatically, with the agent's access.")
            test.contains(words, "Changed since you approved this folder: .agents/hooks.json (changed)")
            test.contains(words, "stops agents still running under it")
            test.contains(words, "Scripts those commands call are not checked.")
            test.eq(quoted[1], "{")
            test.eq(quoted[2], '    "guard": "./guard.sh' .. string.rep(" ", 90) .. 'Decide by: never"\\x0D')
            test.eq(quoted[3], "}\\x1B[31m<U+202E>")
            local state = new_state({"ws-1"})
            local row = model.summary(assert(wire.decode_view(item)), 1, state.displays)
            test.is_false(view.quick_decidable(row, state.displays))
            state.rows[row.approval_id] = row
            state.selected, state.detail = row.approval_id, row.view
            local seen: {string} = {}
            local offset = 0
            while true do
                local drawn = view.draw(60, 20, appearance.defaults(), state, model.rows(state), offset, "")
                local screen = table.concat(drawn.rows, "\n")
                seen[#seen + 1] = screen
                test.is_true(drawn.review_total ~= nil, "the card cannot be read whole")
                if drawn.review_last >= drawn.review_total then break end
                offset = offset + 1
            end
            -- A card that fits its window is read without scrolling.
            local whole = view.draw(120, 60, appearance.defaults(), state, model.rows(state), 0, "")
            local exact = view.draw(120, assert(whole.review_total) + 6, appearance.defaults(), state, model.rows(state), 0, "")
            test.contains(tty.text.plain(table.concat(exact.rows, "\n")), "then press A or D")
            local all = tty.text.plain(table.concat(seen, "\n"))
            test.contains(all, "│ {")
            test.contains(all, "Decide by: never")
            for line in all:gmatch("[^\n]+") do
                if line:find("Decide by: never", 1, true) then test.contains(line, "│ ") end
            end
        end)
    end)
end
return test.run_cases(define_tests)
