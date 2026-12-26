-- MIT. The profile editor is a pure, host-bounded form model.
local test = require("test")
local editor = require("profile_editor")
local protocol = require("protocol")

local function profile(): protocol.Profile
    local value, err = protocol.profile({schema_revision = "bee.agent-profile@3", name = "Original", definition_ref = "bee:codex", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {model = "small", options = {enabled = false, note = "initial"}, system_prompt_append = "Keep changes small."}, bee = {mcp = {{tool = "thread_read", scope = {}}}}})
    if not value then error(tostring(err)) end
    return value
end

local function allowed(): {[string]: unknown}
    return {options = {model = {"small", "large"}, enabled = {false, true}, note = {kind = "text", max_bytes = 16}},
        mcp_tools = {"thread_read", "thread_wait"}, instructions = true}
end

local function profile_without_model(): protocol.Profile
    local value, err = protocol.profile({schema_revision = "bee.agent-profile@3", name = "Original", definition_ref = "bee:codex", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {enabled = false}, system_prompt_append = "Keep changes small."}, bee = {mcp = {{tool = "thread_read", scope = {}}}}})
    if not value then error(tostring(err)) end
    return value
end

local function draft()
    local value, err = editor.new(profile(), allowed())
    if not value then error(tostring(err)) end
    return value
end

local function define_tests()
    test.describe("Saved profile editor", function()
        test.it("round trips role, active and requestable traits and scalar context", function()
            local raw: {[string]: unknown} = profile()
            raw.role = "Review changes"
            raw.active_traits = {"bee.tests:review"}
            raw.requestable = {"bee.tests:remember"}
            raw.context = {project = "Bee", readonly = false}
            local decoded, err = protocol.profile(raw)
            assert(decoded, tostring(err))
            local value = assert(editor.new(decoded, allowed()))
            local result = assert(editor.result(value))
            local fields: {[string]: unknown} = result
            test.eq(fields.role, "Review changes")
            test.eq(fields.active_traits[1], "bee.tests:review")
            test.eq(fields.requestable[1], "bee.tests:remember")
            test.eq(fields.context.readonly, false)
        end)
        test.it("names in a review everything a proposed profile sets", function()
            local raw: {[string]: unknown} = profile()
            raw.role, raw.account, raw.worktree, raw.thread = "Review changes", "work", "dedicated", {thread_id = "thread-1"}
            raw.workdir, raw.placement = {root_ref = "bee.env:workspace_root", path = "legacy"}, {kind = "native", home = "machine"}
            local lines = table.concat(protocol.describe(assert(protocol.profile(raw))), "\n")
            for _, line in ipairs({"Definition: bee:codex", "Role: Review changes", "Account: work", "Worktree: dedicated", "Thread: thread-1",
                "Working folder: bee.env:workspace_root:legacy", "Placement: native (machine home)", "Model: small", "MCP tools: thread_read"}) do test.contains(lines, line) end
        end)
        test.it("keeps no role that is blank and trims the role it keeps", function()
            local raw: {[string]: unknown} = profile()
            raw.role = "  "
            local blank = assert(protocol.profile(raw))
            test.is_nil(blank.role)
            raw.role = "  Review changes "
            local padded = assert(protocol.profile(raw))
            test.eq(padded.role, "Review changes")
            local draft = assert(editor.new(padded, allowed()))
            test.is_true(editor.set(draft, "role", "   "))
            test.is_nil(assert(editor.result(draft)).role)
            test.eq(assert(protocol.overrides({name = "fin2", role = " "})).role, nil)
            test.eq(assert(protocol.overrides({role = " Inspect "})).role, "Inspect")
            test.eq(assert(protocol.overrides({resume_ref = "01a2957e-30d6-7851-99c5-44174a70f1c7"})).resume_ref, "01a2957e-30d6-7851-99c5-44174a70f1c7")
            test.eq(assert(protocol.overrides({worktree = "dedicated"})).worktree, "dedicated")
            test.is_nil(protocol.overrides({worktree = "shared"}))
            test.is_true(editor.set(draft, "worktree", "dedicated"))
            test.eq(assert(editor.result(draft)).worktree, "dedicated")
            test.is_true(editor.set(draft, "worktree", nil))
            test.is_nil(assert(editor.result(draft)).worktree)
            for _, bad in ipairs({"", "-flag", "has space", "../escape", string.rep("a", 129)}) do
                local decoded = protocol.overrides({resume_ref = bad})
                test.is_nil(decoded)
            end
        end)
        test.it("requires host authority for machine home and preserves native selection", function()
            local host = allowed()
            host.placements = {"bee.placement.profiles:native"}
            local closed = assert(editor.new(profile(), host))
            test.is_true(editor.cycle_home(closed))
            test.eq(closed.placement and closed.placement.home, "private")
            test.is_true(editor.cycle_home(closed))
            test.is_nil(closed.placement)
            host.host_home = true
            local admitted = assert(editor.new(profile(), host))
            test.is_true(editor.cycle_home(admitted))
            test.eq(admitted.placement and admitted.placement.kind, "native")
            test.eq(admitted.placement and admitted.placement.home, "machine")
            test.is_true(editor.cycle_home(admitted))
            test.eq(admitted.placement and admitted.placement.home, "private")
            local saved = assert(editor.result(admitted))
            saved.placement = {kind = "native", home = "machine"}
            host.host_home = false
            test.is_nil(editor.new(saved, host))
        end)
        test.it("preserves the initial profile, including a false scalar", function()
            local value = draft()
            test.eq(value.name, "Original")
            test.eq(value.definition_ref, "bee:codex")
            test.eq(value.provider.model, "small")
            test.is_false(value.provider.options.enabled)
            test.eq(value.bee.mcp[1].tool, "thread_read")
            test.eq(value.provider.system_prompt_append, "Keep changes small.")
            test.eq(value.provider.options.note, "initial")
            local result, err = editor.result(value)
            if not result then error(tostring(err)) end
            test.is_false(result.provider.options.enabled)
        end)

        test.it("keeps a folder and a thread choice only where the launch allows the override", function()
            local open, open_error = editor.new(profile(), {options = {model = {"small", "large"}, enabled = {false, true}, note = {kind = "text", max_bytes = 16}},
                mcp_tools = {"thread_read", "thread_wait"}, instructions = true, workdir = true, thread = true})
            if not open then error(tostring(open_error)) end
            test.is_true(editor.set(open, "workdir", {root_ref = "bee.env:workspace_root", path = "legacy/app"}))
            test.is_true(editor.set(open, "thread", {thread_id = "thread-1"}))
            local result, result_error = editor.result(open)
            if not result then error(tostring(result_error)) end
            test.eq(result.workdir and result.workdir.path, "legacy/app")
            test.eq(result.thread and result.thread.thread_id, "thread-1")
            test.is_false(editor.set(open, "workdir", {root_ref = "bee.env:workspace_root", path = "../escape"}))
            test.eq(open.workdir and open.workdir.path, "legacy/app")
            test.is_true(editor.set(open, "workdir", nil))
            test.is_nil(open.workdir)
            local closed = draft()
            local refused, refusal = editor.set(closed, "workdir", {root_ref = "bee.env:workspace_root", path = "legacy"})
            test.is_false(refused)
            test.eq(refusal, "this launch does not allow choosing a folder")
            test.is_false(editor.set(closed, "thread", {thread_id = "thread-1"}))
            -- A saved choice outside the launch policy is refused, not dropped.
            local saved = protocol.profile({schema_revision = "bee.agent-profile@3", name = "Original", definition_ref = "bee:codex", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {system_prompt_append = ""}, bee = {mcp = {}} , workdir = {root_ref = "bee.env:workspace_root", path = "legacy"}})
            if not saved then error("saved profile with a folder") end
            test.is_nil(editor.new(saved, {options = {}, mcp_tools = {}, instructions = false}))
            test.is_nil(protocol.profile({schema_revision = "bee.agent-profile@3", name = "T", definition_ref = "bee:codex", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {}, bee = {mcp = {}} , workdir = {root_ref = "r", path = "/abs"}}))
            test.is_nil(protocol.profile({schema_revision = "bee.agent-profile@3", name = "T", definition_ref = "bee:codex", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {}, bee = {mcp = {}} , thread = {thread_id = "t", title = "x"}}))
        end)

        test.it("edits bounded titles and multiline guidance", function()
            local value = draft()
            local changed, err = editor.set(value, "name", "Edited")
            if not changed then error(tostring(err)) end
            changed, err = editor.set_guidance(value, "Review each change.\nRun tests.")
            if not changed then error(tostring(err)) end
            test.eq(value.name, "Edited")
            changed = editor.set(value, "name", string.rep("x", 81))
            test.is_false(changed)
            test.is_false(editor.set_guidance(value, "bad\27value"))
            test.is_false(editor.set_guidance(value, string.rep("x", 4097)))
            local result, result_error = editor.result(value)
            if not result then error(tostring(result_error)) end
            test.eq(result.provider.system_prompt_append, "Review each change.\nRun tests.")
            changed, err = editor.set_guidance(value, "Replacement\nwith two lines.")
            if not changed then error(tostring(err)) end
            test.eq(value.provider.system_prompt_append, "Replacement\nwith two lines.")
        end)

        test.it("cycles only through host allowed values, retaining false", function()
            local value = draft()
            local changed, err = editor.cycle_option(value, "model")
            if not changed then error(tostring(err)) end
            test.eq(value.provider.model, "large")
            changed, err = editor.cycle_option(value, "model")
            if not changed then error(tostring(err)) end
            test.eq(value.provider.model, "small")
            changed, err = editor.cycle_option(value, "enabled")
            if not changed then error(tostring(err)) end
            test.is_true(value.provider.options.enabled)
            changed, err = editor.cycle_option(value, "foreign")
            test.is_false(changed)
            test.not_nil(err)
            local rows, rows_error = editor.options(value)
            if not rows then error(tostring(rows_error)) end
            test.eq(rows[1].name, "enabled")
            test.is_true(rows[1].value == true)
            test.eq(rows[3].name, "note")
            test.eq(rows[3].kind, "text")
        end)

        test.it("starts an unset allowed option at the selected end", function()
            local value, err = editor.new(profile_without_model(), allowed())
            if not value then error(tostring(err)) end
            local changed, changed_error = editor.cycle_option(value, "model")
            if not changed then error(tostring(changed_error)) end
            test.eq(value.provider.model, "small")
        end)

        test.it("toggles a host tool and refuses tool widening", function()
            local value = draft()
            local changed, err = editor.toggle_tool(value, "thread_wait")
            if not changed then error(tostring(err)) end
            test.eq(value.bee.mcp[2].tool, "thread_wait")
            changed, err = editor.toggle_tool(value, "thread_wait")
            if not changed then error(tostring(err)) end
            test.eq(#(value.bee.mcp or {}), 1)
            changed, err = editor.toggle_tool(value, "outside")
            test.is_false(changed)
            test.not_nil(err)
            local rows, rows_error = editor.tools(value)
            if not rows then error(tostring(rows_error)) end
            test.eq(rows[1].name, "thread_read")
            test.is_true(rows[1].selected)
            test.eq(rows[2].name, "thread_wait")
            test.is_false(rows[2].selected)
            table.insert(value.bee.mcp or {}, {tool = "outside", scope = {}})
            local result = editor.result(value)
            test.is_nil(result)
        end)

        test.it("makes a ticked consent tool's trait requestable and refuses a consent tool without its trait", function()
            local host = allowed()
            host.mcp_tools = {"thread_read", "hub_install"}
            host.consent = {hub_install = "bee.hub:library"}
            local value = assert(editor.new(profile(), host))
            local changed, err = editor.toggle_tool(value, "hub_install")
            if not changed then error(tostring(err)) end
            test.eq(#(value.requestable or {}), 1)
            test.eq((value.requestable or {})[1], "bee.hub:library")
            local rows = assert(editor.tools(value))
            test.eq(rows[1].name, "hub_install")
            test.is_nil(rows[1].needs)
            test.not_nil(editor.result(value))
            test.is_true(editor.cycle_trait(value, "bee.hub:library"))
            rows = assert(editor.tools(value))
            test.eq(rows[1].needs, "bee.hub:library")
            local result, result_error = editor.result(value)
            test.is_nil(result)
            test.contains(tostring(result_error), "hub_install")
            test.contains(tostring(result_error), "bee.hub:library")
            local raw: {[string]: unknown} = profile()
            raw.bee = {mcp = {{tool = "hub_install", scope = {}}}}
            local inconsistent = assert(protocol.profile(raw))
            local refused, refused_error = editor.new(inconsistent, host)
            test.is_nil(refused)
            test.contains(tostring(refused_error), "bee.hub:library")
        end)

        test.it("holds a consent trait exactly while one of its tools is ticked", function()
            local host = allowed()
            host.mcp_tools = {"thread_read", "components", "hub_install", "publish"}
            host.consent = {components = "bee.hub:library", hub_install = "bee.hub:library", publish = "bee.app:share"}
            local value = assert(editor.new(profile(), host))
            test.is_true(editor.toggle_tool(value, "components"))
            test.is_true(editor.toggle_tool(value, "hub_install"))
            test.is_true(editor.toggle_tool(value, "publish"))
            test.eq(table.concat(value.requestable or {}, ","), "bee.hub:library,bee.app:share")
            test.is_true(editor.cycle_trait(value, "bee.app:share"))
            test.eq(table.concat(value.requestable or {}, ","), "bee.hub:library")
            test.is_true(editor.cycle_trait(value, "bee.app:share"))
            test.eq(table.concat(value.active_traits or {}, ","), "bee.app:share")
            test.is_true(editor.toggle_tool(value, "publish"))
            test.eq(#(value.active_traits or {}), 0)
            test.eq(table.concat(value.requestable or {}, ","), "bee.hub:library")
            test.is_true(editor.toggle_tool(value, "components"))
            test.eq(table.concat(value.requestable or {}, ","), "bee.hub:library")
            test.is_true(editor.toggle_tool(value, "hub_install"))
            test.eq(#(value.requestable or {}), 0)
            test.not_nil(editor.result(value))
            local refused, refused_error = editor.cycle_trait(value, "bee.app:share")
            test.is_false(refused)
            test.contains(tostring(refused_error), "publish")
            test.eq(#(value.active_traits or {}), 0)
        end)

        test.it("refuses a stored profile holding a consent trait whose tools are all clear", function()
            local host = allowed()
            host.mcp_tools = {"thread_read", "publish"}
            host.consent = {publish = "bee.app:share"}
            for _, field in ipairs({"requestable", "active_traits"}) do
                local raw: {[string]: unknown} = profile()
                raw[field] = {"bee.app:share"}
                local stored = assert(protocol.profile(raw))
                local refused, refused_error = editor.new(stored, host)
                test.is_nil(refused)
                test.contains(tostring(refused_error), "bee.app:share")
                test.contains(tostring(refused_error), "publish")
            end
        end)

        test.it("refuses profile guidance when the host disables it", function()
            local host = allowed()
            host.instructions = false
            local value, err = editor.new(profile(), host)
            test.is_nil(value)
            test.not_nil(err)
        end)

        test.it("edits bounded text options without applying enum rules", function()
            local value = draft()
            local changed, err = editor.set_text_option(value, "note", "updated")
            if not changed then error(tostring(err)) end
            test.eq(value.provider.options.note, "updated")
            changed = editor.cycle_option(value, "note")
            test.is_false(changed)
            changed = editor.set_text_option(value, "note", "")
            test.is_true(changed)
            test.is_nil(value.provider.options.note)
            changed = editor.set_text_option(value, "note", "bad\27value")
            test.is_false(changed)
            changed = editor.set_text_option(value, "note", "restored")
            test.is_true(changed)
            changed = editor.set_text_option(value, "note", 17)
            test.is_false(changed)
            changed = editor.set_text_option(value, "note", string.rep("x", 17))
            test.is_false(changed)
            local result, result_error = editor.result(value)
            if not result then error(tostring(result_error)) end
            test.eq(result.provider.options.note, "restored")
        end)
    end)
end

return test.run_cases(define_tests)
