-- MIT. Build the public sessions catalog from launch definitions and saved
-- profiles, measuring each route with the host-selected driver locator.
local bounds = require("bounds")
local seam = require("seam")
local canonical = require("canonical")
local funcs = require("funcs")
local protocol = require("protocol")
local harness_catalog = require("harness_catalog")
local definition = require("definition")
local resolution = require("resolution")
local profile_protocol = require("profile_protocol")
local locate = require("locate")
local readiness = require("readiness")
local locate_driver = require("locate_driver")
local configuration_setup = require("configuration_setup")
local hook_capabilities = require("hook_capabilities")
local machines = require("machines")
local system = require("system")
local driver_resolver = require("driver_resolver")
local profile_codec = require("profile_codec")
local driver_types = require("driver_types")
local titles = require("titles")
local M = {}

M.PAGE_SIZE = 64
M.MAX_DEFINITIONS = 64
M.MAX_PROFILE_PAGES = 16
M.PROFILE_CALL = "bee.harness.binding:call"

type Object = {[string]: unknown}
type Kind = "definition" | "profile"
type Status = locate.Status
type Fault = {code: string, message: string, retry: "never" | "same_key" | "refresh" | "reconcile"}
type ProfileRow = {workspace_id: string, profile_id: string, revision: integer, tombstone: boolean, profile: profile_protocol.Profile?, migration_diagnostic: Object?}
type ProfilePage = {workspace_id: string, items: {ProfileRow}, cursor: integer, next_key: string?, complete: boolean}
type Slot = {kind: string, ref: string, title: string, driver: string, measure: () -> (locate.Candidate?, Fault?)}

local function object(value: unknown): Object?
    return bounds.object(value)
end

local function fault(code: string, message: string, retry: "never" | "same_key" | "refresh" | "reconcile"): Fault
    return {code = code, message = message, retry = retry}
end

-- REASON_DIAGNOSTIC marks a candidate whose reason is a host diagnostic
-- rather than guidance for the person; LOGIN_REFUSED one whose login
-- evidence the host refused to read.
M.REASON_DIAGNOSTIC = "reason:diagnostic"
-- DIAGNOSTIC_REASON is what a caller reads for a refusal that is a host
-- diagnostic; the host's own wording names registry entries and stays out of
-- the reply.
M.DIAGNOSTIC_REASON = "This agent's setup is unavailable on this bee."
M.LOGIN_REFUSED = "login:refused"

-- failure_status: an admission refusal's readiness and reason. Only an
-- unsupported capability, which the person's own profile choices cause,
-- is guidance; every other refusal is a host diagnostic.
local function failure_status(raw: unknown): (Status, string, boolean)
    local reply = object(raw)
    local details = reply and object(reply.error) or nil
    local code = details and bounds.id(details.code) or nil
    local message = details and bounds.text(details.message, 16384) or nil
    if code == "NOT_FOUND" then return "missing", message or "The admitted definition is missing.", true end
    if code == "UNAVAILABLE" then return "unconfigured", message or "The route is not configured on this host.", true end
    if code == "UNSUPPORTED_CAPABILITY" then return "incompatible", message or "The route is not compatible with this host.", false end
    if code == "INVALID" then return "incompatible", message or "The route is not compatible with this host.", true end
    return "unknown", message or "The route could not be admitted on this host.", true
end

-- A window profile receives delivered work through the hook events it
-- declares: they mark the end of each turn, when Bee types the next message.
local function receives_work(profile: driver_types.Profile): boolean
    return profile.mode ~= "window" or #profile.hooks.events > 0
end
M.RECEIVES_NONE = "receives_work:no"

-- window_drivers names the drivers whose window profile receives work.
local function window_drivers(pinned: harness_catalog.Pinned): {string}
    local names: {string} = {}
    local bindings = driver_resolver.drivers(pinned)
    for _, binding in ipairs(bindings or {}) do
        local declared = driver_resolver.declaration(pinned, binding)
        local data = declared and bounds.object(declared.data)
        local decoded = data and profile_codec.decode(data.driver)
        for _, profile in ipairs(decoded and decoded.profiles or {}) do
            if profile.mode == "window" and receives_work(profile) then names[#names + 1] = decoded.title; break end
        end
    end
    table.sort(names)
    return names
end

local function definition_driver(pinned: harness_catalog.Pinned, definition_ref: string, entry: Object): (definition.Definition?, driver_types.Binding?, driver_types.Profile?)
    local decoded = definition.decode(definition_ref, entry)
    local binding = decoded and harness_catalog.binding(pinned, decoded.binding_ref)
    local declared = binding and driver_resolver.declaration(pinned, binding)
    local data = declared and bounds.object(declared.data)
    local described = data and profile_codec.decode(data.driver)
    if not decoded or not described then return nil, nil, nil end
    return decoded, described, profile_codec.find(described, decoded.profile_id)
end

-- delivery_refusal is why work sent to a session of the launch definition
-- cannot be delivered, or nil when its driver receives work in that mode.
-- It names the machine this bee runs on.
function M.delivery_refusal(definition_ref: string): string?
    local pinned = harness_catalog.pin()
    local entry = pinned and harness_catalog.entry(pinned, definition_ref)
    local decoded, described, profile = nil, nil, nil
    if pinned and entry then decoded, described, profile = definition_driver(pinned, definition_ref, entry) end
    if not pinned or not decoded or not profile or receives_work(profile) then return nil end
    local active = driver_resolver.active(pinned)
    if not active or not active[decoded.binding_ref] then return nil end
    local title = described and described.title or "agent"
    local machine = machines.read()[system.node.id()]
    return "This " .. title .. " session" .. (machine and (" on " .. machine) or "") .. " can't receive work; choose an agent that can ("
        .. table.concat(window_drivers(pinned), ", ") .. ")."
end

-- undeliverable_definitions is the set of active launch definitions whose
-- window profile declares no turn-end hook and therefore cannot receive work.
function M.undeliverable_definitions(): {[string]: boolean}
    local refused: {[string]: boolean} = {}
    local pinned = harness_catalog.pin()
    local found = pinned and pinned:find({["meta.type"] = definition.TYPE})
    if not pinned or not found then return refused end
    local active: {[string]: boolean}? = nil
    for _, raw in ipairs(found) do
        local entry = object(raw)
        local ref = entry and bounds.id(entry.id) or nil
        if ref and entry then
            local decoded, _, profile = definition_driver(pinned, ref, entry)
            if decoded and profile and not receives_work(profile) then
                if active == nil then active = driver_resolver.active(pinned) or {} end
                if active[decoded.binding_ref] then refused[ref] = true end
            end
        end
    end
    return refused
end

local function dense_rows(value: unknown): {unknown}?
    if type(value) ~= "table" then return nil end
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then return nil end
        count = count + 1
    end
    local rows: {unknown} = {}
    for index = 1, count do
        if value[index] == nil then return nil end
        rows[index] = value[index]
    end
    return rows
end

local function decode_profile_row(workspace: string, raw: unknown): (ProfileRow?, string?)
    local row = object(raw)
    if not row then return nil, "profile snapshot row is not an object" end
    local extra = bounds.fields(row, {"workspace_id", "profile_id", "revision", "tombstone", "profile", "migration_diagnostic", "grant_id", "grant_state", "approving_grant_id"})
    if extra then return nil, "profile snapshot row: " .. extra end
    if row.grant_id ~= nil and not bounds.id(row.grant_id) then return nil,"profile grant identity is invalid" end
    if row.approving_grant_id ~= nil and not bounds.id(row.approving_grant_id) then return nil,"approving profile grant identity is invalid" end
    if row.grant_state ~= nil and not bounds.member(row.grant_state,{"active","revoked","expired","exhausted","missing"}) then return nil,"profile grant state is invalid" end
    local row_workspace = bounds.id(row.workspace_id)
    local profile_id = bounds.id(row.profile_id)
    local revision = bounds.count(row.revision)
    if row_workspace ~= workspace or not profile_id or not revision or revision < 1 then
        return nil, "profile snapshot row identity is invalid"
    end
    if type(row.tombstone) ~= "boolean" then return nil, "profile snapshot row tombstone is invalid" end
    if row.tombstone then
        if row.profile ~= nil then return nil, "profile tombstone contains a value" end
        return {workspace_id = workspace, profile_id = profile_id, revision = revision, tombstone = true, profile = nil}, nil
    end
    if row.migration_diagnostic ~= nil then
        local diagnostic = bounds.object(row.migration_diagnostic)
        if not diagnostic then return nil, "migration diagnostic is invalid" end
        return {workspace_id = workspace, profile_id = profile_id, revision = revision, tombstone = false,
            profile = nil, migration_diagnostic = diagnostic}, nil
    end
    if row.profile == nil then return nil, "profile snapshot row has no value" end
    local profile, profile_error = profile_protocol.profile(row.profile)
    if not profile then return nil, profile_error or "profile snapshot value is invalid" end
    return {workspace_id = workspace, profile_id = profile_id, revision = revision, tombstone = false, profile = profile}, nil
end

local function decode_profile_page(workspace: string, raw: unknown, expected_cursor: integer?, after_key: string?): (ProfilePage?, string?)
    local page = object(raw)
    if not page then return nil, "profile snapshot is not an object" end
    local extra = bounds.fields(page, {"workspace_id", "items", "cursor", "next_key", "complete"})
    if extra then return nil, "profile snapshot: " .. extra end
    local page_workspace = bounds.id(page.workspace_id)
    local cursor = bounds.count(page.cursor)
    if page_workspace ~= workspace or not cursor or type(page.complete) ~= "boolean" then
        return nil, "profile snapshot envelope is invalid"
    end
    if expected_cursor ~= nil and cursor ~= expected_cursor then return nil, "profile snapshot cursor changed" end
    local raw_rows = dense_rows(page.items)
    if not raw_rows or #raw_rows > 64 then return nil, "profile snapshot rows exceed their bound" end
    local rows: {ProfileRow} = {}
    for _, raw_row in ipairs(raw_rows) do
        local row, row_error = decode_profile_row(workspace, raw_row)
        if not row then return nil, row_error end
        rows[#rows + 1] = row
        previous = row.profile_id
    end
    local next_key: string? = nil
    if page.complete then
        if page.next_key ~= nil then return nil, "complete profile snapshot has a continuation" end
    else
        next_key = bounds.id(page.next_key)
        if not next_key or #rows == 0 or next_key ~= rows[#rows].profile_id then
            return nil, "profile snapshot continuation is invalid"
        end
    end
    return {workspace_id = workspace, items = rows, cursor = cursor, next_key = next_key, complete = page.complete}, nil
end

local function profile_rows(workspace: string, definition_ref: string?, query: string?, sort: string?): ({ProfileRow}?, integer?, Fault?)
    local rows: {ProfileRow} = {}
    local after_key = ""
    local expected_cursor: integer? = nil
    local seen: {[string]: boolean} = {}
    while true do
        local request: Object = {operation = "list", workspace_id = workspace, after_key = after_key, limit = 64, definition_ref = definition_ref, query = query, sort = sort}
        if expected_cursor ~= nil then request.expected_cursor = expected_cursor end
        local raw, call_error = funcs.call(M.PROFILE_CALL, request)
        if call_error then return nil, nil, fault("UNAVAILABLE", tostring(call_error), "refresh") end
        local reply = object(raw)
        if not reply or reply.ok ~= true then
            local code = reply and bounds.id(reply.code) or nil
            local message = reply and bounds.text(reply.message, 512) or nil
            return nil, nil, fault(code or "UNAVAILABLE", message or "Saved profiles could not be read.", "refresh")
        end
        local page, page_error = decode_profile_page(workspace, reply.value, expected_cursor, after_key ~= "" and after_key or nil)
        if not page then return nil, nil, fault("UNAVAILABLE", page_error or "Saved profile snapshot is invalid.", "refresh") end
        expected_cursor = expected_cursor or page.cursor
        for _, row in ipairs(page.items) do
            if seen[row.profile_id] then return nil, nil, fault("UNAVAILABLE", "Saved profile snapshot repeats an id.", "refresh") end
            seen[row.profile_id] = true
            rows[#rows + 1] = row
        end
        if page.complete then return rows, expected_cursor, nil end
        after_key = page.next_key
    end
    return rows, expected_cursor, nil
end

local function diagnostic_from(failure: Fault): Fault
    return {code = failure.code, message = failure.message, retry = failure.retry}
end

local function measured_candidate(cache: locate.Cache, readiness_cache: readiness.Cache, kind: Kind, ref: string,
    title: string, revision: integer?, selected: definition.Definition, plan: unknown, refused: unknown,
    generation: integer): (locate.Candidate?, string?)
    local plan_object = object(plan)
    local base_status: Status = "ready"
    local base_reason = ""
    local base_diagnostic = false
    if not plan then base_status, base_reason, base_diagnostic = failure_status(refused) end
    local plan_digest = plan_object and bounds.id(plan_object.plan_digest) or nil
    local binding_digest = plan_object and bounds.id(plan_object.binding_digest) or nil
    local profile_digest = plan_object and bounds.id(plan_object.profile_digest) or nil
    local route_generation = plan_object and bounds.count(plan_object.catalog_generation) or nil
    local input: locate.CandidateInput = {ref = ref, kind = kind, title = title, revision = revision,
        target = "bee.harness.permission.external", binding_ref = selected.binding_ref,
        binding_digest = binding_digest or "unresolved", profile_digest = profile_digest or plan_digest,
        runtime_identity = "local", availability_revision = tostring(route_generation or generation)}
    local value, locate_error = locate.locate(cache, input, function(_: locate.CandidateInput): (locate.LocateObservation?, string?)
        local placement_profile_ref = plan_object and bounds.id(plan_object.placement_profile_ref) or nil
        local probe = readiness.probe(selected.binding_ref, selected.profile_id, readiness_cache, placement_profile_ref, selected.policy_ref)
        if probe.error then return nil, probe.error end
        if not probe.located or not probe.result then return nil, "The active driver does not provide readiness evidence." end
        local reasons: {string} = {}
        if probe.result.reason then reasons[1] = probe.result.reason end
        local features: {string} = {"driver:" .. probe.result.provider}
        if probe.result.login.refused then features[#features + 1] = M.LOGIN_REFUSED end
        for path, capability in pairs(probe.result.capabilities or {}) do
            features[#features + 1] = (capability.supported and "supported:" or "unsupported:") .. path
        end
        table.sort(features)
        local interactive = locate_driver.installed(probe.result)
        return {status = interactive and "ready" or probe.result.status, reasons = reasons, features = features, actions = {}}, nil
    end)
    if not value then return nil, locate_error end
    local status: Status = base_status
    local reason = base_reason
    local diagnostic = false
    if value.status == "ready" then
        if plan then reason = value.reasons[1] or "" else diagnostic = base_diagnostic end
    elseif value.status == "unknown" and not plan then
        -- Keep the admission reason when both layers are inconclusive.
        diagnostic = base_diagnostic
    else
        status, reason = value.status, value.reasons[1] or "Driver readiness is unknown."
    end
    if status ~= "ready" and reason == "" then reason = "The route is not ready on this host." end
    local actions: {locate.Action} = {}
    if status == "ready" then actions[1] = {operation = "session_open", label = "Open session"} end
    local reasons: {string} = {}
    if status == "ready" then reasons = value.reasons else reasons[1] = reason end
    local features: {string} = {}
    for _, feature in ipairs(value.features) do features[#features + 1] = feature end
    if diagnostic and status ~= "ready" then
        features[#features + 1] = M.REASON_DIAGNOSTIC
        reasons[1] = M.DIAGNOSTIC_REASON
    end
    local candidate: locate.Candidate = {ref = value.ref, kind = value.kind, revision = value.revision, title = value.title,
        status = status, checked_at = value.checked_at, reasons = reasons, features = features, actions = actions, hook_capabilities = hook_capabilities.for_driver(plan_object and bounds.id(plan_object.driver_id) or "unknown")}
    return candidate, nil
end

local function unavailable_candidate(cache: locate.Cache, kind: Kind, ref: string, title: string,
    revision: integer?, status: Status, reason: string, generation: integer, diagnostic: boolean?): (locate.Candidate?, string?)
    return locate.locate(cache, {ref = ref, kind = kind, title = title, revision = revision,
        target = "bee.harness.permission.external", binding_ref = "bee.driver.unavailable:binding", binding_digest = "unresolved",
        runtime_identity = "local", availability_revision = tostring(generation)}, function(_: locate.CandidateInput): (locate.LocateObservation?, string?)
        return {status = status, reasons = {diagnostic and M.DIAGNOSTIC_REASON or reason}, features = diagnostic and {M.REASON_DIAGNOSTIC} or {}, actions = {}}, nil
    end)
end

local function candidate_for_definition(pinned: harness_catalog.Pinned, ref: string, entry: Object,
    kind: Kind, title: string, revision: integer?, profile_id: string?, workspace: string,
    cache: locate.Cache, readiness_cache: readiness.Cache, setup_memo: configuration_setup.Memo, generation: integer): (locate.Candidate?, string?)
    local candidate_ref = ref
    if kind == "profile" then
        if not profile_id then return nil, "saved profile identity is missing" end
        candidate_ref = profile_id
    end
    local decoded, decode_error = definition.decode(ref, entry)
    if not decoded then
        return unavailable_candidate(cache, kind, candidate_ref, title, revision, "incompatible",
            decode_error or "The launch definition is invalid.", generation, true)
    end
    local plan: unknown = nil
    local refused: unknown = nil
    if kind == "profile" and profile_id and revision then
        plan, refused = resolution.resolve(ref, nil, workspace, profile_id, revision)
    else
        plan, refused = resolution.read(pinned, ref, decoded.default_mode)
    end
    local candidate, candidate_error = measured_candidate(cache, readiness_cache, kind, candidate_ref, title, revision, decoded, plan, refused, generation)
    if not candidate then return nil, candidate_error end
    local binding = harness_catalog.binding(pinned, decoded.binding_ref)
    local binding_meta = binding and bounds.object(binding.meta)
    local driver = binding_meta and bounds.id(binding_meta.driver_id) or "unknown"
    local result: locate.Candidate = {ref = candidate.ref, kind = candidate.kind, revision = candidate.revision,
        title = candidate.title, status = candidate.status, checked_at = candidate.checked_at,
        features = candidate.features, actions = candidate.actions, reasons = candidate.reasons, hook_capabilities = hook_capabilities.for_driver(driver)}
    if result.status == "ready" and plan then
        local setup, setup_error = configuration_setup.run(plan, workspace, "status", setup_memo)
        if setup and setup.needs_setup then
            result.features[#result.features + 1] = "configuration:needs_setup"
            local reasons: {string} = {"Needs setup: allow Bee to use " .. table.concat(setup.paths, ", ") .. ". Choose Setup; approve in Needs you to continue."}
            result.reasons = reasons
            result.actions[#result.actions + 1] = {operation = "configuration_setup", label = "Setup"}
        elseif setup_error then
            result.status = "unknown"
            local reasons: {string} = {M.DIAGNOSTIC_REASON}
            result.reasons = reasons
            result.features[#result.features + 1] = M.REASON_DIAGNOSTIC
        end
    end
    local selected_profile = driver_resolver.profile(pinned, decoded.binding_ref, decoded.profile_id)
    if selected_profile and not receives_work(selected_profile) then result.features[#result.features + 1] = M.RECEIVES_NONE end
    if decoded.presentation.start_menu then result.features[#result.features + 1] = "presentation:start_menu" end
    return result, candidate_error
end

local function valid_cursor(value: unknown): integer?
    if value == nil then return 0 end
    if type(value) ~= "string" then return nil end
    local digits = value:match("^catalog:([0-9]+)$")
    if not digits then return nil end
    local offset = tonumber(digits)
    if not offset or offset < 0 or offset ~= math.floor(offset) or offset > 1000000 then return nil end
    return math.floor(offset)
end

function M.list(raw: unknown, workspace: string): (locate.Page?, Fault?)
    local request = object(raw)
    if not request then return nil, fault("INVALID", "catalog request must be an object", "never") end
    local extra = bounds.fields(request, {"kind", "include_unavailable", "cursor", "definition_ref", "query", "sort"})
    if extra then return nil, fault("INVALID", "catalog request: " .. extra, "never") end
    local kind = bounds.member(request.kind, {"definition", "profile"})
    if request.kind ~= nil and not kind then return nil, fault("INVALID", "catalog kind is invalid", "never") end
    if request.include_unavailable ~= nil and type(request.include_unavailable) ~= "boolean" then
        return nil, fault("INVALID", "include_unavailable must be boolean", "never")
    end
    local definition_filter = bounds.id(request.definition_ref)
    if request.definition_ref ~= nil and not definition_filter then return nil, fault("INVALID", "definition_ref must be an identifier", "never") end
    local query = bounds.line(request.query, 80)
    if request.query ~= nil and not query then return nil, fault("INVALID", "query must be bounded text", "never") end
    local sort = request.sort == nil and "name" or bounds.member(request.sort, {"name", "driver"})
    if not sort then return nil, fault("INVALID", "sort must be name or driver", "never") end
    local offset = valid_cursor(request.cursor)
    if not offset then return nil, fault("INVALID", "catalog cursor is invalid", "never") end

    local pinned, pin_error = harness_catalog.pin()
    if not pinned then return nil, fault("UNAVAILABLE", pin_error or "Registry catalog is unavailable.", "refresh") end
    local version = pinned:version()
    local generation = version and (bounds.count(version:id()) or 1) or 1
    local locate_cache, cache_error = locate.new(30000)
    if not locate_cache then return nil, fault("INTERNAL", cache_error or "Readiness cache could not be created.", "never") end
    local readiness_cache = readiness.new_cache()
    local setup_memo = configuration_setup.new_memo()
    local slots: {Slot} = {}
    local diagnostics: {Fault} = {}
    local unavailable = 0
    local show_unavailable = request.include_unavailable == true

    local function driver_of(definition_ref: string, entry: Object): string
        if sort ~= "driver" then return "" end
        local decoded = definition.decode(definition_ref, entry)
        local binding = decoded and harness_catalog.binding(pinned, decoded.binding_ref)
        local meta = binding and bounds.object(binding.meta)
        return meta and bounds.id(meta.driver_id) or ""
    end

    if kind == nil or kind == "definition" then
        local found, find_error = pinned:find({["meta.type"] = definition.TYPE})
        if find_error or not found then return nil, fault("UNAVAILABLE", find_error and tostring(find_error) or "Launch definitions could not be read.", "refresh") end
        if #found > M.MAX_DEFINITIONS then return nil, fault("UNAVAILABLE", "Launch definition catalog exceeds its bound.", "refresh") end
        for _, raw_entry in ipairs(found) do
            local entry = object(raw_entry)
            local ref = entry and bounds.id(entry.id) or nil
            if ref and entry and (not definition_filter or ref == definition_filter) then
                local title = bounds.text((object(entry.data) or {}).title, 512) or ref
                slots[#slots + 1] = {kind = "definition", ref = ref, title = title, driver = driver_of(ref, entry),
                    measure = function(): (locate.Candidate?, Fault?)
                        local candidate, candidate_error = candidate_for_definition(pinned, ref, entry, "definition", title,
                            nil, nil, workspace, locate_cache, readiness_cache, setup_memo, generation)
                        if candidate then return candidate, nil end
                        return nil, fault("UNAVAILABLE", candidate_error or "A launch definition could not be measured.", "refresh")
                    end}
            end
        end
    end

    local profiles_incomplete = false
    if kind == nil or kind == "profile" then
        local rows, _, profile_failure = profile_rows(workspace, definition_filter, query, sort)
        if profile_failure then
            profiles_incomplete = true
            diagnostics[#diagnostics + 1] = diagnostic_from(profile_failure)
        end
        for _, row in ipairs(rows or {}) do
            if row.migration_diagnostic then
                local draft = bounds.object(row.migration_diagnostic.draft) or {}
                local title = bounds.line(draft.name, 80) or "Profile needs migration repair"
                slots[#slots + 1] = {kind = "profile", ref = row.profile_id, title = title, driver = "",
                    measure = function(): (locate.Candidate?, Fault?)
                        return (unavailable_candidate(locate_cache, "profile", row.profile_id, title, row.revision,
                            "unknown", "Migration diagnostic: edit this profile before launching", generation)), nil
                    end}
            elseif not row.tombstone and row.profile then
                local profile = row.profile
                local title = titles.join({profile.name, profile.role})
                local entry = harness_catalog.entry(pinned, profile.definition_ref)
                if not entry then
                    slots[#slots + 1] = {kind = "profile", ref = row.profile_id, title = title, driver = "",
                        measure = function(): (locate.Candidate?, Fault?)
                            return (unavailable_candidate(locate_cache, "profile", row.profile_id, title,
                                row.revision, "missing", "The profile's launch definition is not installed.", generation)), nil
                        end}
                else
                    slots[#slots + 1] = {kind = "profile", ref = row.profile_id, title = title, driver = driver_of(profile.definition_ref, entry),
                        measure = function(): (locate.Candidate?, Fault?)
                            local candidate, candidate_error = candidate_for_definition(pinned, profile.definition_ref, entry,
                                "profile", title, row.revision, row.profile_id, workspace, locate_cache,
                                readiness_cache, setup_memo, generation)
                            if candidate then return candidate, nil end
                            return nil, fault("UNAVAILABLE", candidate_error or "A saved profile could not be measured.", "refresh")
                        end}
                end
            end
        end
    end

    if query and query ~= "" then
        local needle = query:lower()
        local filtered: {Slot} = {}
        for _, slot in ipairs(slots) do
            if slot.title:lower():find(needle, 1, true) or slot.ref:lower():find(needle, 1, true) then filtered[#filtered + 1] = slot end
        end
        slots = filtered
    end
    table.sort(slots, function(left: Slot, right: Slot): boolean
        if sort == "driver" and left.driver ~= right.driver then return left.driver < right.driver end
        if left.title ~= right.title then return left.title < right.title end
        if left.kind ~= right.kind then return left.kind < right.kind end
        return left.ref < right.ref
    end)
    local function built(rows: {locate.Candidate}, position: integer): (locate.Page?, Fault?)
        local next_cursor: string? = nil
        if position < #slots then next_cursor = "catalog:" .. tostring(position) end
        local page, page_error = locate.page(rows, position >= #slots and not profiles_incomplete, diagnostics, next_cursor)
        if not page then return nil, fault("INTERNAL", page_error or "Catalog page could not be built.", "never") end
        local result: locate.Page = page
        result.unavailable_count = unavailable
        return result, nil
    end
    -- A page measures candidates in slot order from the cursor until the
    -- finished reply reaches the value bound or the page holds PAGE_SIZE rows;
    -- the cursor is the slot position after the last one the page consumed.
    -- The running size is the page envelope plus each row's encoding and a
    -- separator.
    unavailable = #slots
    local envelope_page, envelope_fault = built({}, #slots)
    if not envelope_page then return nil, envelope_fault end
    unavailable = 0
    envelope_page.complete = false
    local envelope = canonical.encode(envelope_page, protocol.MAX_VALUE_BYTES, protocol.MAX_VALUE_DEPTH)
    if not envelope then return nil, fault("INTERNAL", "Catalog page envelope exceeds the value bound.", "never") end
    local size = #envelope - #"[]"
    local rows: {locate.Candidate} = {}
    local position = offset
    local added_diagnostics = 0
    while position < #slots and #rows < M.PAGE_SIZE do
        local slot = slots[position + 1]
        local candidate, measure_fault = slot.measure()
        seam.call("bee.threads.sessions.catalog.measured", {ref = slot.ref})
        local diagnostic_size = 0
        if measure_fault then
            local encoded = canonical.encode(measure_fault, protocol.MAX_VALUE_BYTES, protocol.MAX_VALUE_DEPTH)
            if not encoded then return nil, fault("INTERNAL", "A catalog diagnostic exceeds the value bound.", "never") end
            diagnostic_size = #encoded + ((#diagnostics + added_diagnostics > 0) and 1 or 0)
        end
        if candidate and (candidate.status == "ready" or show_unavailable) then
            local encoded = canonical.encode(candidate, protocol.MAX_VALUE_BYTES, protocol.MAX_VALUE_DEPTH)
            if not encoded then return nil, fault("INTERNAL", "A catalog row exceeds the value bound.", "never") end
            local grown = size + #encoded + (#rows > 0 and 1 or 0)
            if #rows > 0 and grown > protocol.MAX_VALUE_BYTES then break end
            rows[#rows + 1] = candidate
            size = grown
        end
        if candidate and candidate.status ~= "ready" then unavailable = unavailable + 1 end
        if measure_fault then
            diagnostics[#diagnostics + 1] = measure_fault
            added_diagnostics = added_diagnostics + 1
            size = size + diagnostic_size
        end
        position = position + 1
    end
    local page, page_fault = built(rows, position)
    if not page then return nil, page_fault end
    if #rows > 1 and not protocol.json(page) then
        return nil, fault("INTERNAL", "Catalog page exceeds the value bound.", "never")
    end
    return page, nil
end

return M
