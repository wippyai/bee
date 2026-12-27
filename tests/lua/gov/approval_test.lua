-- SPDX-License-Identifier: MIT
-- The install request: its prompt names the title, version and migrations,
-- and it is filed only for the generation it was reviewed at.
local test = require("test")
local fixtures = require("fixtures")
local bounds = require("bounds")
local approval = require("approval")
local admission = require("admission")
local artifact = require("artifact")
local store = require("store")
local canonical = require("canonical")
local hash = require("hash")

local WS = string.rep("b", 32)
local SLOT = "apprdemo"

local function sample_review(migrations: {admission.Migration}?, permissions: {string}?): (artifact.Artifact, admission.Review)
    local art = assert((artifact.create({
        {id = "app.apprdemo:app", kind = "process.lua", meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "Approval Demo", revision = "1",
            instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"},
        }}, data = {source = "return {main = function() end}", method = "main"}},
    }, {node = "local", component = "app.apprdemo", version = "1.0.0", maker = "test"})))
    local profile = assert((admission.profile_for(WS, SLOT, "local", {local_node = "local"})))
    local review = assert((admission.admission(art, profile)))
    if migrations then review.migrations = migrations end
    if permissions then review.capability_lines = permissions end
    return art, review
end

local function define_tests()
    test.describe("Governance approval request", function()
        test.after_all(fixtures.gov_cleanup())
        test.it("raises an approval naming the title, version, and migrations, and fences generation ", function()
            local migs: {admission.Migration} = {{id = "app.apprdemo:create_notes", database = "notes", ordinal = 1, checksum = string.rep("a", 64), source = "return true", dependencies = {}}}
            local art, review = sample_review(migs)
            review.reads = {"the login ~/.gem/creds.json"}
            local seen_prompt = ""
            local fake: any = {
                call = function(_self: any, method: string, request: unknown): (unknown?, unknown?)
                    local req = assert(bounds.object(request))
                    if method == "bee.approvals.binding:request" then
                        local prompt = assert(bounds.object(req.prompt))
                        seen_prompt = tostring(prompt.text)
                        local prop = assert(bounds.object(req.proposal))
                        local dig = assert(hash.sha256(assert(canonical.encode(prop))))
                        return {ok = true, value = {approval_id = "appr-unit-1", proposal_digest = dig, state = "pending"}}, nil
                    end
                    return {ok = true, value = {}}, nil
                end,
            }
            local slot: admission.Slot = {workspace = WS, name = SLOT}
            local existing = store.get_install(slot)
            local base_gen = existing and existing.generation or 0
            local out, err = approval.propose({slot = slot, expected_generation = base_gen, artifact = art.digest, review = review},
                {executor = fake})
            test.not_nil(out, tostring(err and err.message))
            test.eq(assert(out).phase, "waiting for you")
            test.eq(assert(out).install.approval_id, "appr-unit-1")
            test.eq(assert(out).install.generation, base_gen + 1)
            test.contains(seen_prompt, "Approval Demo")
            test.contains(seen_prompt, "1.0.0")
            test.contains(seen_prompt, "app.apprdemo:create_notes")
            test.contains(seen_prompt, "It reads the login ~/.gem/creds.json in your home folder.")
            test.contains(seen_prompt, "notes")

            -- Stale generation is refused (G1 fence).
            local stale, serr = approval.propose({slot = slot, expected_generation = base_gen, artifact = art.digest, review = review},
                {executor = fake})
            test.is_nil(stale)
            test.eq(assert(serr).code, "CONFLICT")
        end)

        test.it("names as changes only the permissions the installed version did not have", function()
            local art, review = sample_review(nil, {"Use an isolated application database named notes", "Read owned threads"})
            local _, installed = sample_review(nil, {"Use an isolated application database named notes"})
            local filed: {[string]: unknown} = {}
            local fake: any = {
                call = function(_self: any, method: string, request: unknown): (unknown?, unknown?)
                    if method == "bee.approvals.binding:request" then
                        filed = assert(bounds.object(assert(bounds.object(assert(bounds.object(request)).proposal)).payload))
                        return {ok = true, value = {approval_id = "appr-unit-2", state = "pending"}}, nil
                    end
                    return {ok = true, value = {}}, nil
                end,
            }
            local slot: admission.Slot = {workspace = WS, name = SLOT}
            local existing = store.get_install(slot)
            local out, err = approval.propose({slot = slot, expected_generation = existing and existing.generation or 0, artifact = art.digest, review = review},
                {executor = fake, prev_review = installed})
            test.not_nil(out, tostring(err and err.message))
            test.eq(#(filed.resolved_capabilities :: {string}), 2)
            test.eq(table.concat(filed.permission_changes :: {string}, "; "), "Read owned threads")
        end)
    end)
end

return test.run_cases(define_tests)
