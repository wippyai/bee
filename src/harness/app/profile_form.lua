-- MIT. Load and save Agent form values through the existing profile authority.
-- Saving preferences never starts a harness or creates a thread.
local funcs = require("funcs")
local uuid = require("uuid")
local bounds = require("bounds")
local catalog = require("catalog")
local definition = require("definition")
local protocol = require("protocol")
local editor = require("editor")
local descriptors = require("descriptors")
local preferences = require("preferences")
local placement_profiles = require("placement_profiles")
local validation = require("validation")
local json = require("json")
local canonical = require("canonical")
local readiness = require("readiness")
local trait_access = require("trait_access")
local gateway_surface = require("gateway_surface")
local app_traits = require("app_traits")
local credential_sources = require("credential_sources")
local M = {}
-- What a profile form opens: a definition for a new profile, or a saved
-- profile, whose own definition applies.
type Subject = {definition_ref: string?, title: string, saved_profile_id: string?, saved_profile_revision: integer?}
type TraitRow = {id: string, title: string, gated: boolean}
-- How Bee named a new profile: the name it proposed among the names the
-- driver's saved profiles hold, and the agent title a proposal derives from.
type Naming = {title: string?, taken: {string}, proposed: string}
type Form = {naming: Naming?, traits: {TraitRow}?,permission_transport: boolean?, driver_name: string?, placement_names: {[string]: string}?, leases: {string}?, readiness: string?, credentials: {string}?,conflict: boolean?, workspace_id: string, profile_id: string, revision: integer, draft: editor.Draft,
    credential_keys: {[string]: boolean}?, credential_set: {[string]: boolean}?, definition_digest: string?, credential_definition: definition.Definition?, default_private_home: boolean?,
    save_key: string, remove_key: string, pending: string?, submitted: protocol.Profile?,
    fields: {[string]: {label: string, section: string, order: integer, group: string?, default: unknown, default_source: string?, value_schema: {[string]: unknown}?}}?, unsupported: {string}?,
    migration_diagnostic: {[string]: unknown}?, repair_json: string?, driver_note: string?}

function M.permission_summary(form: Form): string?
    local pinned = catalog.pin()
    local descriptor = pinned and validation.driver(pinned, form.draft.driver_binding_ref)
    local selected = protocol.preferences(form.draft)
    return descriptor and selected and preferences.permission_summary(descriptor, selected.options) or nil
end

-- review is what the person approves before a profile that reaches past its
-- confinement is saved, or nil when nothing needs approval.
function M.review(form: Form): (string?, string?)
    local profile, invalid = editor.result(form.draft)
    if not profile then return nil, invalid end
    local pinned, pin_error = catalog.pin()
    if not pinned then return nil, pin_error end
    local descriptor, schema_error = validation.driver(pinned, profile.driver_binding_ref)
    if not descriptor then return nil, schema_error end
    local placement, placement_error = placement_profiles.placement(editor.placement_ref(profile))
    if not placement then return nil, placement_error end
    local review, review_error = preferences.review(descriptor, assert(protocol.preferences(profile)).options, placement)
    if not review then return nil, review_error end
    local selected, terms_error = validation.terms(pinned, profile.definition_ref, nil, editor.placement_ref(profile))
    if not selected then return nil, terms_error end
    local credentials = profile.bee.credential_refs or definition.credential_names(selected.definition, profile.placement and profile.placement.kind or "native", true)
    review = review .. "\nSelected credentials: " .. (#credentials == 0 and "none" or table.concat(credentials, ", "))
    for _, line in ipairs(protocol.shown(profile, {"account", "workdir", "worktree"})) do review = review .. "\n" .. line end
    return review, nil
end

function M.credential_names(form: Form): {string}
    if not form.credential_definition then return form.credentials or {} end
    local placement = form.draft.placement
    local private = placement and placement.kind == "native" and placement.home == "private" or placement == nil and form.default_private_home == true
    return definition.credential_names(form.credential_definition, placement and placement.kind or "native", private)
end

local function call(request: unknown): ({[string]: unknown}?, string?, string?)
    local raw, err = funcs.call("bee.harness.binding:call", request)
    if err then return nil, tostring(err) end
    local reply = bounds.object(raw)
    if not reply then return nil, "Profile store returned an invalid reply" end
    if reply.ok ~= true then
        return nil, bounds.text(reply.message, 512) or "Profile operation refused", bounds.id(reply.code) or "UNAVAILABLE"
    end
    local value = bounds.object(reply.value)
    if not value then return nil, "Profile store returned no value" end
    return value, nil
end

-- The names the workspace's saved profiles of one driver hold.
local function names(workspace: string): ({string}?, string?)
    local taken: {string} = {}
    local after: string? = nil
    local cursor: integer? = nil
    repeat
        local page, err = call({operation = "list", workspace_id = workspace, limit = 64, after_key = after, expected_cursor = cursor})
        if not page then return nil, err end
        for _, raw in ipairs(bounds.array(page.items, 64) or {}) do
            local item = bounds.object(raw)
            local profile = item and bounds.object(item.profile)
            local name = profile and bounds.line(profile.name, protocol.MAX_NAME_BYTES)
            if profile and name then taken[#taken + 1] = name end
        end
        cursor = bounds.count(page.cursor)
        after = page.complete ~= true and bounds.id(page.next_key) or nil
    until not after
    return taken, nil
end

local function docker(profile: protocol.Profile): boolean
    return profile.placement ~= nil and profile.placement.kind == "docker"
end

-- The name a new profile takes after its placement changes: Bee's proposal
-- follows the placement until the person writes a name of their own.
function M.placement_name(form: Form, current: string): string
    local naming = form.naming
    if not naming or not naming.title or current ~= naming.proposed then return current end
    naming.proposed = protocol.free_name(protocol.default_name(naming.title, docker(form.draft)), naming.taken)
    return naming.proposed
end

-- The saved profile at the selected revision, or the reason it cannot be used.
function M.refresh(form: Form): (Form?, string?)
    if form.pending or form.repair_json then return nil, "Finish the pending save or definition repair first" end
    local profile, err = editor.snapshot(form.draft)
    if not profile then return nil, err end
    local refreshed, refresh_error = M.load(form.workspace_id, {definition_ref = profile.definition_ref, title = profile.name}, false, profile)
    if not refreshed then return nil, refresh_error end
    refreshed.profile_id, refreshed.revision = form.profile_id, form.revision
    refreshed.save_key, refreshed.remove_key = form.save_key, form.remove_key
    refreshed.naming = form.naming
    return refreshed, nil
end

function M.saved(workspace: string, id: string, revision: integer): (protocol.Profile?, string?, {[string]: unknown}?)
    local saved, read_error = call({operation = "get", workspace_id = workspace, profile_id = id})
    if not saved then return nil, read_error end
    if saved.workspace_id ~= workspace or saved.profile_id ~= id or saved.revision ~= revision or saved.tombstone ~= false then
        return nil, "Profile changed. Refresh and select it again."
    end
    local diagnostic = bounds.object(saved.migration_diagnostic)
    if diagnostic then return nil, nil, diagnostic end
    return protocol.profile(saved.profile)
end

-- profile_line words the saved profile a session started from: its stored
-- name and the revision the session recorded.
function M.profile_line(workspace: string, saved: {id: string, revision: integer}?): string
    if not saved then return "Profile: none" end
    local stored = call({operation = "get", workspace_id = workspace, profile_id = saved.id})
    local profile = stored and stored.tombstone == false and protocol.profile(stored.profile) or nil
    return "Profile: " .. (profile and profile.name or "removed") .. " (revision " .. tostring(saved.revision) .. ")"
end

function M.load(workspace: string, choice: Subject, duplicate: boolean, initial: protocol.Profile?): (Form?, string?)
    local id, revision = choice.saved_profile_id or "", choice.saved_profile_revision or 0
    local profile: protocol.Profile? = initial
    local diagnostic: {[string]: unknown}? = nil
    if choice.saved_profile_id then
        local value, value_error, repair = M.saved(workspace, id, revision)
        diagnostic = repair
        if not value and not repair then return nil, value_error end
        if value and choice.definition_ref and value.definition_ref ~= choice.definition_ref then return nil, "Profile definition changed" end
        profile = value
    end
    local migration_draft = diagnostic and bounds.object(diagnostic.draft)
    local definition_ref = profile and profile.definition_ref or choice.definition_ref or (migration_draft and bounds.id(migration_draft.definition_ref))
    local function repair_only(reason: string?): (Form?, string?)
        if initial and not choice.saved_profile_id then return nil, reason or "Agent definition is missing" end
        if not migration_draft and profile then
            migration_draft = profile
            diagnostic = {source = profile, reasons = {reason or "Agent definition is missing"}}
        end
        if not diagnostic or not migration_draft then return nil, reason or "Agent definition is missing" end
        local base: protocol.Profile = {schema_revision = protocol.SCHEMA, definition_ref = definition_ref or "migration:repair", driver_binding_ref = "migration:repair", name = bounds.line(migration_draft.name, protocol.MAX_NAME_BYTES) or "Migration repair", provider = {}, bee = {}}
        local draft, err = editor.new(base, {options = {}, mcp_tools = {}, instructions = false, placements = {}})
        if not draft then return nil, err end
        if duplicate then
            local fresh, fresh_error = uuid.v7()
            if not fresh then return nil, tostring(fresh_error) end
            id, revision = fresh, 0
        end
        local save_key, save_error = uuid.v7()
        local remove_key, remove_error = uuid.v7()
        if not save_key or not remove_key then return nil, tostring(save_error or remove_error) end
        return {workspace_id = workspace, profile_id = id, revision = revision, draft = draft, save_key = save_key, remove_key = remove_key,
            migration_diagnostic = diagnostic, repair_json = canonical.encode(migration_draft), fields = {}, unsupported = {}}, nil
    end
    if not definition_ref then return repair_only() end
    local pinned = catalog.pin()
    if not pinned then return repair_only("Agent definitions could not be read") end
    local selected, terms_error = validation.terms(pinned, definition_ref, profile and profile.driver_binding_ref or nil, profile and editor.placement_ref(profile) or nil)
    if not selected then return repair_only(terms_error) end
    local decoded, descriptor = selected.definition, selected.descriptor
    local policy_data, host, surface_error = gateway_surface.expand(pinned, selected.policy, true)
    if not policy_data then return repair_only(surface_error) end
    local tools, tools_error = bounds.ids(policy_data.gateway_tools or {}, true)
    if not tools then return repair_only(tools_error) end
    local mcp: {protocol.Mcp} = {}
    for _, tool in ipairs(tools) do mcp[#mcp + 1] = {tool = tool, scope = {}} end
    -- A tool a requestable trait of the host surface gates is gated in this
    -- launch; a new profile offers it the same way. The application tools
    -- trait is host-managed: the form presents the installed applications'
    -- own traits in its place.
    local hosts, hosts_error = trait_access.hosts(pinned)
    if not hosts then return nil, hosts_error end
    local surface = host == nil and bounds.object(policy_data.gateway_surface) or {}
    local access = host and host.access or bounds.object(surface.access) or {}
    local requestable = bounds.ids(access.traits, true) or {}
    local gated = gateway_surface.gated(hosts, requestable)
    local consent: {[string]: string} = {}
    local consent_traits: {string} = {}
    for _, tool in ipairs(tools) do
        local trait = gated[tool]
        if trait and not trait_access.expands(hosts, trait) then
            consent[tool] = trait
            if not bounds.member(trait, consent_traits) then consent_traits[#consent_traits + 1] = trait end
        end
    end
    table.sort(consent_traits)
    local base: protocol.Profile = {schema_revision = protocol.SCHEMA, name = choice.title,
        definition_ref = definition_ref, driver_binding_ref = decoded.binding_ref, provider = {}, bee = {mcp = mcp},
        requestable = #consent_traits > 0 and consent_traits or nil}
    if profile then base = profile end
    local naming: Naming? = nil
    if duplicate or id == "" then
        local fresh, fresh_error = uuid.v7()
        if not fresh then return nil, tostring(fresh_error) end
        id, revision = fresh, 0
        if not initial then
            local taken, taken_error = names(workspace)
            if not taken then return nil, taken_error end
            local title = not profile and choice.title or nil
            base.name = protocol.free_name(title and protocol.default_name(title, docker(base)) or base.name, taken)
            naming = {title = title, taken = taken, proposed = base.name}
        end
    end
    -- A folder or thread choice is offered only where the definition and its
    -- launch policy both allow the override; admission checks it again.
    local function allows(name: string): boolean
        return definition.allows(decoded, name) and definition.policy_admits(policy_data.allowed_overrides, name)
    end
    local probed = readiness.probe(decoded.binding_ref, decoded.profile_id, readiness.new_cache(), editor.placement_ref(base), decoded.policy_ref)
    local capabilities = probed.result and probed.result.capabilities or {}
    local compiled, compile_error = preferences.compile(descriptor, policy_data, policy_data.fixture ~= true and capabilities or nil, nil, nil, nil, nil, selected.placement)
    if not compiled then return repair_only(compile_error) end
    local metadata: {[string]: {label: string, section: string, order: integer, group: string?, default: unknown, default_source: string?, value_schema: {[string]: unknown}?}} = {}
    local unsupported: {string} = {}
    local form_options: {[string]: unknown} = {}
    for name, row in pairs(compiled.fields) do
        local field = row.declaration
        if field.path then
            local label = bounds.line(field.label, 80) or name
            metadata[name] = {label = label, section = bounds.member(field.section, {"basic", "advanced"}) or "advanced", order = bounds.count(field.order) or 0,
                group = bounds.line(field.group, 80), default = row.default, default_source = row.default_source, value_schema = bounds.object(field.value_schema)}
            if row.locked_reason then unsupported[#unsupported + 1] = label .. ": " .. row.locked_reason
            elseif row.allowed and name ~= "system_prompt_append" then
                local spec = descriptors.runtime_spec(field)
                local restriction = row.allowed
                if restriction.kind == "enum" then form_options[name] = restriction.values
                elseif restriction.kind == "text" then form_options[name] = restriction
                elseif spec.type == "boolean" then form_options[name] = {false, true}
                elseif spec.type == "json" or spec.type == "ids" then form_options[name] = {kind = "declared"}
                else form_options[name] = {kind = "text", max_bytes = bounds.count(spec.max) or 512} end
            end
        end
    end
    local prompt = compiled.fields.system_prompt_append
    local prompt_available = prompt ~= nil and prompt.locked_reason == nil
    local create = initial and not choice.saved_profile_id and editor.edit or editor.new
    local draft, draft_error = create(base, {options = form_options,
        host_home = policy_data.allow_host_home == true, placements = policy_data.placement_profiles or {editor.NATIVE}, mcp_tools = tools, consent = consent, instructions = prompt_available, workdir = allows("workdir"), thread = allows("thread")})
    if not draft then
        if profile then
            migration_draft = profile
            diagnostic = {source = profile, reasons = {draft_error or "Saved preferences are outside the current host policy"}}
            return repair_only()
        end
        return nil, draft_error
    end
    local save_key, save_error = uuid.v7()
    local remove_key, remove_error = uuid.v7()
    if not save_key or not remove_key then return nil, tostring(save_error or remove_error) end
    local leases: {string} = {}
    local raw_leases, lease_error = funcs.call("bee.approvals.binding:grant", {operation = "list", workspace_id = workspace, domain = "runtime_lease"})
    local lease_reply = not lease_error and bounds.object(raw_leases)
    local lease_value = lease_reply and lease_reply.ok == true and bounds.object(lease_reply.value)
    for _, raw in ipairs(lease_value and bounds.array(lease_value.grants, 64) or {}) do
        local row = bounds.object(raw)
        local ref = row and bounds.id(row.approval_id)
        if ref and row and row.state == "active" then leases[#leases + 1] = ref end
    end
    for _, ref in ipairs(base.bee.approval_leases or {}) do if not bounds.member(ref, leases) then leases[#leases + 1] = ref end end
    local placement_names: {[string]: string} = {}
    for _, ref in ipairs(bounds.ids(policy_data.placement_profiles or {editor.NATIVE}, true) or {}) do
        local place = catalog.entry(pinned, ref)
        local meta = place and bounds.object(place.meta)
        placement_names[ref] = meta and bounds.line(meta.title, 80) or ref
    end
    local default_private = true
    local listed = catalog.read(pinned)
    for _, binding in ipairs(listed and listed.bindings or {}) do
        if binding.binding_id == decoded.binding_ref then
            for _, profile in ipairs(binding.profiles) do
                if profile.id == decoded.profile_id then default_private = profile.private_home end
            end
        end
    end
    local keys, keys_error = credential_sources.keys()
    if not keys then return nil, "Credential sources are unavailable: " .. tostring(keys_error) end
    local credential_keys: {[string]: boolean} = {}
    for name in pairs(keys) do credential_keys[name] = true end
    local credential_set: {[string]: boolean} = {}
    for name in pairs(credential_keys) do
        local raw_state, state_error = funcs.call("bee.harness.binding:set_credential", {workspace_id = workspace, definition_ref = definition_ref,
            expected_definition_digest = decoded.digest, name = name})
        local reported = bounds.object(raw_state)
        local reported_value = reported and reported.ok == true and bounds.object(reported.value)
        if not state_error and reported_value then credential_set[name] = reported_value.present == true end
    end
    local credential_choices = definition.credential_names(decoded, base.placement and base.placement.kind or "native",
        base.placement and base.placement.kind == "native" and base.placement.home == "private" or base.placement == nil and default_private)
    local traits: {TraitRow} = {}
    local offered: {[string]: boolean} = {}
    for _, id in ipairs(requestable) do offered[id] = true end
    for _, raw in ipairs(bounds.array(surface.traits, 64) or {}) do
        local trait = bounds.object(raw)
        if trait and type(trait.id) == "string" then offered[trait.id] = true end
    end
    local entries, trait_error = pinned:find({["meta.type"] = "agent.trait"})
    if not entries or trait_error then return nil, "Trait catalog is unavailable" end
    for _, entry in ipairs(entries) do
        if offered[entry.id] then
            local meta = bounds.object(entry.meta) or {}
            local data = bounds.object(entry.data) or {}
            local carried = bounds.ids(data.tools, true) or {}
            local backed = meta.application_ref ~= nil
            for _, name in ipairs(carried) do if bounds.member(name, tools) then backed = true end end
            if trait_access.expands(hosts, entry.id) then
                local installed, err = app_traits.catalog(workspace)
                if not installed then return nil, err end
                for _, trait in ipairs(installed.traits) do
                    traits[#traits + 1] = {id = trait.id, title = trait.title, gated = true}
                end
            elseif backed then
                traits[#traits + 1] = {id = entry.id, title = bounds.line(meta.title, 80) or entry.id,
                    gated = bounds.member(entry.id, requestable) ~= nil or meta.application_ref ~= nil or data.listens ~= nil or data.hooks ~= nil}
            end
        end
    end
    table.sort(traits, function(a: TraitRow, b: TraitRow): boolean return a.title < b.title end)
    return {naming = naming, traits = traits, workspace_id = workspace, profile_id = id, revision = revision, draft = draft,
        permission_transport = policy_data.permission_exchange ~= nil,
        driver_name = selected.driver_name, placement_names = placement_names, leases = leases, readiness = probed.result and (probed.result.reason or ("Runtime " .. (probed.result.executable.version or "version unavailable"))) or probed.error,
        save_key = save_key, remove_key = remove_key, fields = metadata, unsupported = unsupported, credentials = credential_choices,
        credential_keys = credential_keys, credential_set = credential_set, credential_definition = decoded, definition_digest = decoded.digest, default_private_home = default_private,
        migration_diagnostic = diagnostic, repair_json = migration_draft and canonical.encode(migration_draft) or nil}, nil
end

function M.option_errors(form: Form): ({[string]: string}, string?)
    local profile, invalid = editor.snapshot(form.draft)
    if not profile then return {}, invalid end
    local pinned, pin_error = catalog.pin()
    if not pinned then return {}, pin_error end
    local selected, terms_error = validation.terms(pinned, profile.definition_ref, nil, editor.placement_ref(profile) or editor.NATIVE)
    if not selected then return {}, terms_error end
    return preferences.option_errors(selected.descriptor, selected.policy, assert(protocol.preferences(profile)).options, selected.placement)
end

-- change_driver opens the chosen driver's form with what the person set that
-- does not depend on a driver: name, role, instructions, context, folder, thread
-- and the traits the new driver offers. Its model and provider options start
-- from the new driver's defaults; driver_note says what did not carry over.
function M.change_driver(form: Form, choice: Subject): (Form?, string?)
    if form.pending then return nil, "Finish the pending profile operation first" end
    local selected, err = M.load(form.workspace_id, choice, true)
    if not selected then return nil, err end
    selected.profile_id, selected.revision = form.profile_id, form.revision
    selected.save_key, selected.remove_key = form.save_key, form.remove_key
    local previous, next_draft = form.draft, selected.draft
    for _, id in ipairs({"name", "role", "context", "workdir", "thread"}) do
        local value = (previous :: {[string]: unknown})[id]
        local admitted = (id ~= "workdir" or next_draft._allowed.workdir) and (id ~= "thread" or next_draft._allowed.thread)
        if value ~= nil and admitted then
            local carried, carry_error = editor.set(next_draft, id, value)
            if not carried then return nil, carry_error end
        end
    end
    local guidance = previous.provider.system_prompt_append
    if guidance and guidance ~= "" and next_draft._allowed.instructions then
        local carried, carry_error = editor.set_guidance(next_draft, guidance)
        if not carried then return nil, carry_error end
    end
    local offered: {[string]: boolean} = {}
    for _, trait in ipairs(selected.traits or {}) do offered[trait.id] = true end
    local lost: {string} = {}
    local function carry(ids: {string}?): {string}
        local kept: {string} = {}
        for _, id in ipairs(ids or {}) do
            if offered[id] then kept[#kept + 1] = id else lost[#lost + 1] = id end
        end
        return kept
    end
    -- The new driver's form starts with its consent traits requestable behind
    -- its chosen tools; a carried choice keeps a trait active.
    local consent_defaults = next_draft.requestable or {}
    next_draft.active_traits = carry(previous.active_traits)
    next_draft.requestable = carry(previous.requestable)
    for _, id in ipairs(consent_defaults) do
        if not bounds.member(id, next_draft.active_traits) and not bounds.member(id, next_draft.requestable) then
            next_draft.requestable[#next_draft.requestable + 1] = id
        end
    end
    local titles: {[string]: string} = {}
    for _, trait in ipairs(form.traits or {}) do titles[trait.id] = trait.title end
    local note = "Driver changed to " .. (selected.driver_name or choice.title) .. ". Its model and provider options start from its defaults."
    if #lost > 0 then
        local names: {string} = {}
        for _, id in ipairs(lost) do names[#names + 1] = titles[id] or id end
        note = note .. " Not offered by this driver: " .. table.concat(names, ", ") .. "."
    end
    selected.driver_note = note
    return selected, nil
end

function M.save(form: Form): (boolean, string?)
    if form.pending == "remove" then return false, "Resolve profile removal before saving" end
    local profile, err = editor.result(form.draft)
    if form.repair_json then
        local decoded, decode_error = json.decode(form.repair_json)
        if decode_error then return false, "Migration repair is invalid JSON" end
        profile, err = protocol.profile(decoded)
    end
    if form.submitted then profile = form.submitted end
    if not profile then return false, err end
    if profile.bee.permission_answers and profile.bee.permission_answers ~= "provider" and not form.permission_transport then
        return false, "This host has no accepted permission transport. Use provider answers."
    end
    local stored, invalid = protocol.storage(profile)
    if not stored then return false, invalid end
    local pinned = catalog.pin()
    if not pinned then return false, "Profile schema registry is unavailable" end
    local profile_error = validation.check(pinned, profile) or validation.ceiling(pinned, profile, nil, true)
    if profile_error then return false, profile_error end
    form.pending, form.submitted = "save", profile
    local saved, save_error, save_code = call({operation = "put", workspace_id = form.workspace_id,
        profile_id = form.profile_id, expected_revision = form.revision, idempotency_key = form.save_key, profile = profile})
    if not saved then
        if save_code == "CONFLICT" then form.pending = nil; form.submitted = nil; form.conflict = true
        elseif save_code == "INVALID_ARGUMENT" then form.pending = nil; form.submitted = nil end
        return false, save_error
    end
    if saved.workspace_id ~= form.workspace_id or saved.profile_id ~= form.profile_id
        or saved.revision ~= form.revision + 1 or saved.tombstone ~= false then
        return false, "Profile save returned an unexpected identity"
    end
    return true, nil
end

function M.copy(form: Form): (boolean, string?)
    local id, err = uuid.v7()
    local save_key, key_error = uuid.v7()
    if not id or not save_key then return false, tostring(err or key_error) end
    local taken, taken_error = names(form.workspace_id)
    if not taken then return false, taken_error end
    local named, name_error = editor.set(form.draft, "name", protocol.free_name(form.draft.name, taken))
    if not named then return false, name_error end
    form.profile_id, form.revision, form.save_key = id, 0, save_key
    form.pending, form.submitted, form.conflict = nil, nil, nil
    return true, nil
end
function M.reload(form: Form): (Form?, string?)
    local saved, err = call({operation = "get", workspace_id = form.workspace_id, profile_id = form.profile_id})
    if not saved then return nil, err end
    local revision = bounds.count(saved.revision)
    if not revision or saved.tombstone ~= false then return nil, "Profile is no longer available" end
    return M.load(form.workspace_id, {title = form.draft.name, saved_profile_id = form.profile_id, saved_profile_revision = revision}, false)
end
function M.remove(form: Form): (boolean, string?)
    if form.pending == "save" then return false, "Resolve profile saving before removing" end
    if form.revision < 1 then return false, "This profile has not been saved" end
    form.pending = "remove"
    local saved, err = call({operation = "remove", workspace_id = form.workspace_id,
        profile_id = form.profile_id, expected_revision = form.revision, idempotency_key = form.remove_key})
    if not saved then return false, err end
    if saved.workspace_id ~= form.workspace_id or saved.profile_id ~= form.profile_id
        or saved.revision ~= form.revision + 1 or saved.tombstone ~= true then
        return false, "Profile removal returned an unexpected identity"
    end
    return true, nil
end
return M
