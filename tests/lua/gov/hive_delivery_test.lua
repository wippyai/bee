-- SPDX-License-Identifier: MIT
-- A version one bee published reaches another bee's Library as shared, and
-- installing it there raises that bee's own approval and nothing on the source.
local test = require("test")
local bounds = require("bounds")
local uuid = require("uuid")
local hash = require("hash")
local canonical = require("canonical")
local artifact = require("artifact")
local admission = require("admission")
local share = require("share")
local install = require("install")
local replica_fixture = require("replica_fixture")
local governed = require("governed")
local library = require("library")

local sources: {string} = {}

local function reply(value: unknown): governed.Reply
    local result = governed.reply({ok = true, value = value})
    if not result then error("valid fixture reply was rejected") end
    return result
end

local function define_tests()
    test.describe("hive delivery of an application version", function()
        test.it("publishes on one bee, appears as shared on another, and installs through that bee's approval", function()
            local suffix = assert(uuid.v7()):gsub("-", ""):sub(1, 10)
            local source_node = "node-a-" .. suffix
            sources[#sources + 1] = source_node
            local node = "node-b-" .. suffix
            local workspace = string.rep("e", 32)
            local slot_name = "hnotes" .. suffix:sub(1, 6)
            local exact = assert((artifact.create({
                {id = "app." .. slot_name .. ":app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "Notes", revision = "1",
                    instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"},
                }}, data = {source = "return {main = function() end}", method = "main"}},
            }, {node = source_node, component = "app." .. slot_name, version = "1.0.0", maker = "Claude Code"})))

            -- Bee A shares the version it made onto the Sync feed.
            local sent, serr = share.send(source_node, exact)
            test.not_nil(sent, tostring(serr and serr.message))

            -- Bee B reads available versions; its Library lists it as shared from bee A.
            local all_avail = share.available(workspace)
            local mine: {share.Available} = {}
            for _, item in ipairs(all_avail) do
                if item.origin.node == source_node and item.digest == exact.digest then mine[#mine + 1] = item end
            end
            test.eq(#mine, 1)
            local state = library.new(workspace)
            test.is_true(governed.apply_list(state.governed, reply({owner_node = node, installs = {}})))
            test.is_true(governed.apply_available(state.governed, reply({owner_node = node, versions = mine})))
            local shared = library.rows(state, "shared")
            test.eq(#shared, 1)
            test.eq(shared[1].name, "Notes")
            test.eq(shared[1].version, "1.0.0")
            test.eq(shared[1].status, "Shared")
            test.eq(shared[1].source, "from another machine")
            test.eq(#library.rows(state, "installed"), 0)
            local made_by = ""
            for _, line in ipairs(library.version_lines(state, shared[1])) do
                if line.label == "Made by" then made_by = line.value end
            end
            test.eq(made_by, "Claude Code")
            state.machines = {[source_node] = "laptop"}
            test.eq(library.rows(state, "shared")[1].source, "from laptop")

            -- Install on bee B: read replicated artifact, run admission, propose approval.
            local fetched = assert((share.read(source_node, mine[1].version_key, mine[1].descriptor_digest)))
            assert((artifact.save(fetched)))
            local profile = assert((admission.profile_for(workspace, slot_name, source_node, {local_node = node})))
            local review = assert((admission.admission(fetched, profile)))
            local requested = false
            local fake_approvals: any = {
                call = function(_self: any, method: string, request: unknown): (unknown?, unknown?)
                    test.eq(method, "bee.approvals.binding:request")
                    requested = true
                    local input = assert(bounds.object(request))
                    local proposal = assert(bounds.object(input.proposal))
                    return {ok = true, value = {approval_id = "approval-" .. suffix,
                        proposal_digest = assert(hash.sha256(assert(canonical.encode(proposal))))}}, nil
                end,
            }
            local out, perr = install.propose({
                slot = {workspace = workspace, name = slot_name},
                expected_generation = 0, artifact = fetched.digest, review = review,
            }, {executor = fake_approvals})
            test.not_nil(out, tostring(perr and perr.message))
            test.eq(assert(out).phase, "waiting for you")
            test.is_true(requested)

            -- Library on bee B shows Waiting for your approval from laptop.
            test.is_true(governed.apply_list(state.governed, reply({owner_node = node, installs = {{
                workspace = workspace, slot = slot_name, generation = assert(out).install.generation,
                phase = "waiting for you", approval_id = assert(out).install.approval_id,
                title = "Notes", version = "1.0.0", source_node = source_node,
                component = "app." .. slot_name, maker = "Claude Code", follow = false,
            }}})))
            local waiting = library.rows(state, "installed")
            test.eq(#waiting, 1)
            test.eq(waiting[1].status, "Waiting for your approval")
            test.eq(waiting[1].source, "from laptop")
            test.eq(#library.rows(state, "shared"), 0)
        end)
    end)
end

return function(options)
    return replica_fixture.run(test.run_cases(define_tests), sources, options)
end
