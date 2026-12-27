-- MIT. A person-approved Hub installation request: the agent names a package,
-- the host resolves its exact plan, and one approval carries the plan digest
-- with the dependency, policy, migration and auto-start changes the person
-- decides on. The approved digest authorizes application. Pure:
-- nothing here calls the Hub, the approval owner or the registry.
local bounds = require("bounds")
local semver = require("semver")
local requirements = require("requirements")
local approved = require("approved")
local broad_authority = require("broad")
local own_data = require("own_data")
local M = {}
M.REF = "bee.hub:apply"
M.SOURCE = "hub"
type Object = {[string]: unknown}
type Kind = "install" | "uninstall"
type Parameter = requirements.Parameter
type Decoded = {kind: Kind, component: string, version: string?, parameters: {Parameter}}
type Context = approved.Context
type Request = {action: string, component: string, version: string, migration_policy: string, parameters: {Parameter}}
type Verified = {request: Request, digest: string}
type Status = approved.Status

local component_name = approved.component

-- decode: the agent's wire shape. Install names a component and optionally
-- an exact version; uninstall names only the component.
function M.decode(kind: Kind, raw: unknown): (Decoded?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "installation request must be an object" end
    local allowed: {string} = {"component"}
    if kind == "install" then allowed = {"component", "version", "parameters"} end
    local extra = bounds.fields(value, allowed)
    if extra then return nil, extra end
    local component = component_name(value.component)
    if not component then return nil, "component must name a Hub package as owner/name" end
    local parameters, parameter_error = requirements.parameters(value.parameters or {})
    if not parameters then return nil, parameter_error end
    if value.version == nil then return {kind = kind, component = component, version = nil, parameters = parameters}, nil end
    local version = bounds.line(value.version, 128)
    if not version or not semver.parse(version) then return nil, "version must be an exact package version" end
    return {kind = kind, component = component, version = version, parameters = parameters}, nil
end

-- The plan action for an install: update when this installer already holds
-- a managed dependency root for the component, else install.
function M.action(decoded: Decoded, installed_raw: unknown): (string?, string?)
    if decoded.kind == "uninstall" then return "uninstall", nil end
    local installed = bounds.object(installed_raw)
    if not installed then return nil, "installed inventory is malformed" end
    local roots, roots_error = bounds.array(installed.roots, 128)
    if not roots then return nil, "installed inventory roots are malformed: " .. tostring(roots_error) end
    local action = "install"
    for _, raw_root in ipairs(roots) do
        local root = bounds.object(raw_root)
        local id = root and bounds.id(root.id) or nil
        local component = root and component_name(root.component) or nil
        if not root or not id or not component or type(root.managed) ~= "boolean" then
            return nil, "installed inventory root is malformed"
        end
        if root.managed and component == decoded.component then
            action = "update"
        end
    end
    return action, nil
end

-- The highest version a Hub details page lists that is not yanked.
function M.latest(details_raw: unknown): (string?, string?)
    local details = bounds.object(details_raw)
    if not details or type(details.versions) ~= "table" then return nil, "package details are malformed" end
    local selected: string? = nil
    for _, raw_version in ipairs(details.versions) do
        local item = bounds.object(raw_version)
        local version = item and bounds.line(item.version, 128) or nil
        if item and version and item.yanked == false and semver.parse(version) then
            if not selected or (semver.compare(version, selected) or 0) > 0 then selected = version end
        end
    end
    if not selected then return nil, "package has no installable version" end
    return selected, nil
end

-- The Hub plan request. Install and update run the package's migrations
-- under the host's migration grants; uninstall blocks on applied migrations.
function M.request(action: string, component: string, version: string?, parameters: {Parameter}?): Object
    if action == "uninstall" then return {action = action, component = component, migration_policy = "block"} end
    local result: Object = {action = action, component = component, version = version, migration_policy = "up"}
    if parameters and #parameters > 0 then result.parameters = parameters end
    return result
end

local function lines(): {string}
    local result: {string} = table.create(4, 0)
    return result
end

local function joined(raw: unknown): string
    if type(raw) ~= "table" then return "" end
    local parts: {string} = {}
    for _, item in ipairs(raw) do
        if type(item) == "string" then parts[#parts + 1] = item end
    end
    return table.concat(parts, ", ")
end

local VERBS: {[string]: string} = {add = "added", update = "replaced", remove = "removed"}

local function dependency_line(item: Object): string?
    local component = bounds.line(item.component, 160)
    local change = bounds.member(item.change, {"install", "update", "remove", "keep"})
    if not component or not change then return nil end
    if change == "install" then return "install " .. component .. " " .. tostring(item.version) end
    if change == "update" then
        return "update " .. component .. " " .. tostring(item.previous_version) .. " -> " .. tostring(item.version)
    end
    if change == "remove" then return "remove " .. component .. " " .. tostring(item.previous_version) end
    local reason = bounds.line(item.reason, 4096)
    if reason then return "keep " .. component .. " " .. tostring(item.version) .. ": " .. reason end
    return ""
end

local function policy_line(item: Object): string?
    local id = bounds.line(item.id, 160)
    local verb = VERBS[tostring(item.change)]
    if not id or not verb then return nil end
    local shown = verb .. ": " .. id .. " allows " .. joined(item.actions) .. " on " .. joined(item.resources)
    if type(item.groups) == "table" and #item.groups > 0 then shown = shown .. " for every member of " .. joined(item.groups) end
    if item.expression == true then shown = shown .. " where its expression holds" end
    return shown
end

function M.idempotency_key(context: Context, digest: string): string? return approved.idempotency_key("hub-install", context, digest) end

function M.effect_key(approval_id: string): string
    return "hub-install:" .. approval_id
end

-- proposal: the exact approval body for a ready plan. The person sees the
-- package, version, source, dependency changes, the security policies the
-- change adds, replaces or removes, migrations it runs and entries that
-- start themselves. The plan digest binds every one of them.
function M.proposal(plan_raw: unknown, context: Context): (Object?, string?, string?)
    local plan = bounds.object(plan_raw)
    if plan and plan.route == "requirements" then
        local missing = bounds.ids((bounds.object(plan.requirements) or {}).missing)
        return nil, nil, "package needs values for " .. table.concat(missing or {}, ", ") .. "; give each in parameters"
    end
    local digest = plan and bounds.digest_hex(plan.digest) or nil
    local request = plan and bounds.object(plan.request) or nil
    if not plan or not digest or not request then return nil, nil, "Hub plan is malformed" end
    if plan.ready ~= true then return nil, nil, "package needs requirement values the person selects in the Library" end
    local action = bounds.member(request.action, {"install", "update", "uninstall"})
    local component = component_name(request.component)
    local migration_policy = bounds.member(request.migration_policy, {"up", "block"})
    local revision = bounds.count(plan.base_revision)
    if not action or not component or not migration_policy or not revision then
        return nil, nil, "Hub plan request is malformed"
    end
    local version = action == "uninstall" and "" or bounds.line(request.version, 128)
    if not version then return nil, nil, "Hub plan version is malformed" end
    local parameters, parameter_error = requirements.parameters(request.parameters or {})
    if not parameters then return nil, nil, parameter_error end
    local dependencies, policies, starts = lines(), lines(), lines()
    local migrations: {Object} = {}
    if plan.conversion ~= nil then
        local conversion = bounds.object(plan.conversion)
        local selected = conversion and bounds.dense_list(conversion.roots, 128, "component roots") or nil
        if not conversion or conversion.version ~= 1 or not selected then return nil, nil, "Hub root conversion is malformed" end
        dependencies[#dependencies + 1] = "transfer component roots to host ownership"
        for _, raw in ipairs(selected) do
            local root = bounds.object(raw)
            local component = root and component_name(root.component) or nil
            if not root or not component then return nil, nil, "Hub root conversion is malformed" end
            dependencies[#dependencies + 1] = component
        end
    end
    for _, raw in ipairs((plan.modules or {})) do
        local item = bounds.object(raw)
        local shown = item and dependency_line(item) or nil
        if not shown then return nil, nil, "Hub plan module is malformed" end
        if shown ~= "" then dependencies[#dependencies + 1] = shown end
    end
    for _, raw in ipairs((plan.policy_changes or {})) do
        local item = bounds.object(raw)
        local shown = item and policy_line(item) or nil
        if not shown then return nil, nil, "Hub plan policy change is malformed" end
        policies[#policies + 1] = shown
    end
    local databases = own_data.items(plan.databases)
    if not databases then return nil, nil, "Hub plan databases are malformed" end
    -- A database lists the migrations its package runs there; what remains
    -- changes data the package does not keep for itself.
    local own: {[string]: boolean} = {}
    for _, database in ipairs(databases) do own[database.id] = true end
    for _, raw in ipairs((plan.migrations or {})) do
        local item = bounds.object(raw)
        local id = item and bounds.line(item.id, 160) or nil
        local target = item and bounds.line(item.target_db, 160) or nil
        if not id or not target then return nil, nil, "Hub plan migration is malformed" end
        if not own[target] then migrations[#migrations + 1] = {id = id, target_db = target} end
    end
    for _, raw in ipairs((plan.starts or {})) do
        local id = bounds.line(raw, 160)
        if not id then return nil, nil, "Hub plan auto start is malformed" end
        starts[#starts + 1] = id
    end
    -- Broad authority leads what the person reads, in the wording every surface
    -- shares; the proposal carries each power of each entry.
    local broad = broad_authority.items(plan.broad)
    if not broad then return nil, nil, "Hub plan broad authority is malformed" end
    local verb = action == "uninstall" and "Remove " or (action == "update" and "Update " or "Install ")
    local question = verb .. component .. (version ~= "" and (" " .. version) or "") .. " from the Hub?"
    local proposal: Object = {kind = "operation", ref = M.REF, revision = digest, input_digest = digest,
        payload = {action = action, component = component, version = version, source = M.SOURCE, review = {title = question},
            plan_digest = digest, base_revision = revision, migration_policy = migration_policy, parameters = parameters,
            dependency_changes = dependencies, permission_changes = policies, broad = broad, databases = databases, migrations = migrations,
            auto_start = starts, binding_id = context.binding_id, thread_id = context.thread_id, action_id = context.action_id,
            attempt_id = context.attempt_id}}
    local prompt = question
    if #broad > 0 then prompt = question .. " It asks for broad authority:\n" .. table.concat(broad_authority.lines(broad), "\n") end
    for _, line in ipairs(own_data.lines(databases, component, action == "uninstall")) do prompt = prompt .. "\n" .. line end
    return proposal, prompt, nil
end

-- verify: the approval the agent names must be its own request for this
-- thread and attempt under the host policy. The Hub request and digest come
-- from the recorded proposal, never from the agent.
function M.verify(view_raw: unknown, subject: string, workspace_id: string, policy: string,
    context: Context): (Verified?, string?)
    local payload, digest, refused = approved.payload(view_raw, M.REF, "installation", subject, workspace_id, policy, context)
    if not payload or not digest then return nil, refused end
    local action = bounds.member(payload.action, {"install", "update", "uninstall"})
    local component = component_name(payload.component)
    local migration_policy = bounds.member(payload.migration_policy, {"up", "block"})
    if not action or not component or not migration_policy then
        return nil, "recorded proposal is malformed"
    end
    local version = ""
    if action ~= "uninstall" then
        local recorded = bounds.line(payload.version, 128)
        if not recorded then return nil, "recorded proposal version is malformed" end
        version = recorded
    end
    local parameters, parameter_error = requirements.parameters(payload.parameters or {})
    if not parameters then return nil, parameter_error end
    return {request = {action = action, component = component, version = version,
        migration_policy = migration_policy, parameters = parameters}, digest = digest}, nil
end

-- The Hub apply request the approved proposal names.
function M.apply_request(verified: Verified): Object
    local request = verified.request
    if request.action == "uninstall" then
        return {action = "uninstall", component = request.component, migration_policy = request.migration_policy}
    end
    local result: Object = {action = request.action, component = request.component, version = request.version,
        migration_policy = request.migration_policy}
    if #request.parameters > 0 then result.parameters = request.parameters end
    return result
end

local DONE: {[string]: boolean} = {complete = true}
function M.decision(view_raw: unknown): Status return approved.decision(view_raw, "installation") end
function M.status(reply_raw: unknown): Status return approved.status(reply_raw, DONE, "the Hub operation did not complete") end
function M.effect_result(reply_raw: unknown): Object return approved.effect_result(reply_raw, DONE) end

return M
