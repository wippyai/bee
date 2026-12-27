-- SPDX-License-Identifier: MIT
-- Library governed client projection and facade request builders.
local test = require("test")
local model = require("model")

local DIGEST = string.rep("a", 64)
local DIGEST_B = string.rep("b", 64)

local function reply(value: unknown): model.Reply
    local result = model.reply({ok = true, value = value})
    if not result then error("valid fixture reply was rejected") end
    return result
end

local function available(slot: string, version: string, owner: string?, author: string?, title: string?): {[string]: unknown}
    return {
        digest = DIGEST, title = title or "Sample", version_key = "key-" .. slot .. "-" .. version,
        descriptor_digest = DIGEST_B,
        origin = {node = owner or "node-source", component = "app." .. slot, version = version, maker = author or ""},
    }
end

local function install_item(slot: string, version: string, phase: string, opts: {[string]: unknown}?): {[string]: unknown}
    local row: {[string]: unknown} = {
        workspace = "workspace-destination", slot = slot, generation = 1, phase = phase,
        title = "Notes", version = version, source_node = "node-source", component = "app." .. slot,
        maker = "", follow = false,
    }
    for k, v in pairs(opts or {}) do row[k] = v end
    return row
end

local function define_tests()
    test.describe("Library governed client", function()
        test.it("routes every operation through the one destination facade contract", function()
            local state = model.new("workspace-destination")
            test.eq(model.CALL, "bee.gov:destination_call")
            test.eq(model.SHARE, "bee.gov:delivery_call")
            test.eq(model.list_request(state).operation, "list")
            test.eq(model.available_request(state).operation, "available")
            test.eq(model.get_request(state, "notes").operation, "get")
            test.eq(model.remove_request(state, "notes", 2).operation, "remove")
            test.eq(model.remove_request(state, "notes", 2).expected_generation, 2)
            test.eq(model.back_request(state, "notes", 2).operation, "back")
            test.eq(model.follow_request(state, "notes", true, 2).operation, "follow")
            test.eq(model.recover_request(state, "notes").operation, "recover")
            test.eq(model.share_request(state, "notes", "1.0.0").operation, "publish")
            local preview = model.preview_hub_request(state, "bee/progress", "1.0.0", {}, DIGEST)
            test.eq(preview.operation, "preview_hub")
            test.eq(preview.artifact_digest, DIGEST)
            local install_hub = model.install_hub_request(state, "bee/progress", "1.0.0", {}, DIGEST)
            test.eq(install_hub.operation, "install_hub")
            test.eq(install_hub.artifact_digest, DIGEST)
        end)

        test.it("decodes available versions and builds explicit install requests", function()
            local state = model.new("workspace-destination")
            test.is_true(model.apply_available(state, reply({
                owner_node = "node-destination",
                versions = {available("notes", "2.0.0", "node-source", "Claude Code", "Hive Tasks")},
            })))
            test.eq(model.own_node(state), "node-destination")
            test.eq(#state.available, 1)
            local item = state.available[1]
            test.eq(item.source_workspace, "notes")
            test.eq(item.version, "2.0.0")
            test.eq(item.author, "Claude Code")
            test.eq(item.title, "Hive Tasks")
            local req = model.install_request(state, item, true)
            test.eq(req.operation, "install")
            test.eq(req.slot, "notes")
            test.eq(req.source_owner, "node-source")
            test.eq(req.follow, true)
        end)

        test.it("decodes installs, finds by slot, and phrases every phase for people", function()
            local state = model.new("workspace-destination")
            test.is_true(model.apply_list(state, reply({
                owner_node = "node-destination",
                installs = {
                    install_item("notes", "1.0.1", "installed", {
                        generation = 3, application = "app.notes:main", previous_version = "1.0.0", follow = true,
                    }),
                    install_item("tally", "1.0.0", "waiting for you", {generation = 1, approval_id = "app-1"}),
                    install_item("broken", "1.0.0", "left out", {
                        generation = 2, problem = {code = "MISSING_FOLDER", message = "folder cmd/ is missing", remedy = "restore it"},
                    }),
                    install_item("gone", "1.0.0", "removed", {generation = 4}),
                },
            })))
            test.eq(#state.installs, 4)
            local notes = assert(model.find_install(state, "notes"))
            test.eq(notes.application, "app.notes:main")
            test.eq(notes.previous_version, "1.0.0")
            test.is_true(notes.follow)
            test.contains(model.phase_notice(assert(model.find_install(state, "tally"))), "Needs you")
            test.contains(model.phase_notice(notes), "installed")
            test.contains(model.phase_notice(assert(model.find_install(state, "broken"))), "folder cmd/ is missing")
            test.contains(model.phase_notice(assert(model.find_install(state, "gone"))), "removed")
        end)

        test.it("decodes destination refusals and rejects malformed replies", function()
            local refused = assert(model.reply({ok = false, error = {code = "BLOCKED", message = "no activation profile"}}))
            test.is_false(refused.ok)
            test.eq(refused.error.code, "BLOCKED")
            test.is_nil(model.reply("not a reply"))
            local state = model.new("workspace-destination")
            test.is_false(model.apply_list(state, refused))
            test.eq(state.fault, "BLOCKED: no activation profile")
            test.is_false(model.apply_available(state, nil))
            test.contains(state.notice, "No answer")
        end)

        test.it("decodes Hub preview reviews and projects rows without crashing when absent", function()
            local state = model.new("workspace-destination")
            test.is_nil(model.review_rows(state))
            test.is_true(model.set_hub_review(state, reply({
                workspace = "workspace-destination", slot = "hub:bee/progress",
                component = "bee/progress", version = "1.0.0", title = "Progress",
                artifact_digest = DIGEST, ready = true, diagnostics = {},
                migrations = {
                    {id = "app.progress:m1", database = "progress", ordinal = 1},
                    {id = "app.progress:m2", database = "progress", ordinal = 2},
                },
                pending_migrations = 2, capabilities = {"Database progress"}, applications = {"app.progress:app"},
            })))
            test.is_true(state.hub_review_ready)
            state.technical = true
            local rows = assert(model.review_rows(state))
            local joined = {}
            for _, row in ipairs(rows) do joined[#joined + 1] = row.text .. " " .. tostring(row.summary or "") end
            local body = table.concat(joined, "\n")
            test.contains(body, "Verdict ready")
            test.contains(body, "pending migrations 2")
            test.contains(body, DIGEST)
            test.is_true(model.set_hub_review(state, reply({
                workspace = "workspace-destination", slot = "hub:bee/progress",
                component = "bee/progress", version = "1.0.0", title = "Progress",
                artifact_digest = DIGEST, ready = false,
                diagnostics = {{code = "DENIED", target = "hub:bee/progress", message = "refused by ceiling", remedy = "adjust profile"}},
                migrations = {}, pending_migrations = 0, capabilities = {}, applications = {},
            })))
            test.is_false(state.hub_review_ready)
            local blocked = assert(model.review_rows(state))
            test.contains(blocked[2].text, "Verdict blocked")
            test.is_false(model.set_hub_review(state, assert(model.reply({ok = false, error = {code = "CONFLICT", message = "artifact changed"}}))))
            test.is_nil(state.hub_review)
            test.is_nil(model.review_rows(state))
            test.contains(state.fault, "CONFLICT")
        end)
    end)
end

return test.run_cases(define_tests)
