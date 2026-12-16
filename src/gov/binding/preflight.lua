-- MIT. Internal preflight over a host-resolved immutable closure. This helper
-- neither resolves packages nor grants authority or publishes registry changes.
local canonical = require("canonical")
local hash = require("hash")
local json = require("json")
local protected_kernel = require("protected_kernel")
local application_admission = require("application_admission")
local capability_grants = require("capability_grants")
local policy_groups = require("policy_groups")
local incoming = require("incoming")
local M = {}
-- application_checkpoint_invalid marks an application the desktop cannot open
-- and application_problem names its meta.application field; stored candidates
-- are decoded by these exact names and shapes. groups are the qualified groups
-- a security policy joins; binding_methods are a contract.binding's
-- "<contract> <function>" pairs and binding_default marks a binding that makes
-- itself a contract's default. meta_type is the entry's meta.type and
-- application_role marks an application declaring meta.application.role.
type Entry = {id: string, kind: string, package: string, digest: string, references: {string}, auto_start: boolean,
    grants: {string}, modules: {string}, config_objects: {string}?, config_lists: {string}?,
    config_empty: {string}?, security_actor: boolean?, security_groups: boolean?, application_checkpoint_invalid: boolean?,
    application_problem: string?,
    application_unplaced: boolean?, load_error: string?, groups: {string}?,
    binding_default: boolean?, binding_methods: {string}?, meta_type: string?, application_role: boolean?,
    meta_command: boolean?, application_ref: string?,
    claims: {string}?, launch_authority: {string}?, policy_ref: string?}
-- Retained state needs identity and edges for collision, removal and kernel
-- checks. Only definitions used as content evidence carry a digest.
type StateEntry = {id: string, kind: string, package: string, references: {string}, digest: string?}
type Artifact = {component: string, version: string, digest: string, dependencies: {string}, namespaces: {string}}
-- One entry of an application's meta.application.capabilities, measured
-- against the host catalog revision it was resolved with.
type CapabilityRequest = {application: string, package: string, capability: string,
    parameters: {[string]: string | {string}}, reason: string, catalog_revision: integer, template_revision: integer}
type Requirement = {id: string, package: string, value: string?, expected_kind: string?, targets: {string},
    configuration_digest: string?}
type Migration = {id: string, target_db: string, checksum: string, ordinal: integer}
type DatabaseBinding = {database_id: string, table_prefix: string?}
type DatabaseEvidence = {database_id: string, table_prefix: string?, kind: string, package: string, digest: string}
type AdmissionEvidence = {kind: "absent"} | {kind: "measured", value: application_admission.Measurement}
type CapabilityEvidence = {kind: "absent"} |
    {kind: "new", proposal: capability_grants.Proposal, review: capability_grants.Review} |
    {kind: "installed", proposal: capability_grants.Proposal, installed: capability_grants.Installed,
        review: capability_grants.Review}
type HostEvidence = {application_admission: AdmissionEvidence, capability: CapabilityEvidence}
-- capabilities is present only when the closure's application lists any.
type Candidate = {destination_node: string, source_node: string, base_revision: integer, base_digest: string,
    artifacts: {Artifact}, entries: {Entry}, requirements: {Requirement}, capabilities: {CapabilityRequest}?,
    migrations: {Migration}}
type Context = {registry_preparation: unknown?, node_id: string, registry_revision: integer, registry_digest: string, policy_digest: string,
    packages: {[string]: boolean}, namespaces: {[string]: boolean}, kinds: {[string]: boolean}, types: {[string]: boolean}?, claims: {[string]: string}?, databases: {[string]: boolean},
    grants: {[string]: boolean}, modules: {[string]: boolean},
    database_bindings: {[string]: DatabaseBinding}?,
    entries: {[string]: StateEntry} | {[string]: Entry}, installed_entries: {[string]: Entry}?, applied: {[string]: Migration}, applied_databases: {[string]: DatabaseEvidence}?, generated_databases: {[string]: string}?, exact_expansion: boolean,
    migration_barrier: boolean, auto_start: boolean, super_edit: boolean?, protected: protected_kernel.Manifest?, host_evidence: HostEvidence,
    module_capabilities: {[string]: {string}}?}
type Diagnostic = {code: string, target: string, message: string, remedy: string}
type Report = {schema_revision: string, plan_digest: string, destination_node: string,
    base_revision: integer, policy_digest: string, ready: boolean, diagnostics: {Diagnostic}, pending_migrations: {string}}
local function digest(value: string): boolean
    return #value == 64 and value:match("^[0-9a-f]+$") ~= nil
end
local function identifier(value: string): boolean
    return #value > 0 and #value <= 160 and not value:find("%c")
end
-- The runtime unpacks these kinds into a typed config. A field it reads as a
-- list refuses an object at apply, a field it reads as a nested config refuses
-- a list, and an empty declared field crosses into the destination as neither,
-- so review answers for all three here.
local CONFIG_LISTS: {[string]: {[string]: boolean}} = {
    ["function.lua"] = {modules = true},
    ["library.lua"] = {modules = true},
    ["process.lua"] = {modules = true},
    ["workflow.lua"] = {modules = true},
}
local CONFIG_OBJECTS: {[string]: {[string]: boolean}} = {
    ["function.lua"] = {imports = true, security = true, pool = true},
    ["library.lua"] = {imports = true},
    ["process.lua"] = {imports = true, security = true},
    ["workflow.lua"] = {imports = true},
}
-- Exported so the authoring guide and its test derive the destination's
-- configuration-shape rule from the tables that enforce it, not from memory.
M.CONFIG_LISTS = CONFIG_LISTS
M.CONFIG_OBJECTS = CONFIG_OBJECTS
-- A pending migration is reported as its target database and its entry id,
-- joined by a newline; migration_parts reads one back.
function M.migration_key(item: {target_db: string, id: string}): string
    return item.target_db .. "\n" .. item.id
end
function M.migration_parts(key: string): (string?, string?)
    local target_db, id = key:match("^([^\n]+)\n([^\n]+)$")
    return target_db, id
end
local function normalize_report(raw: unknown): (Report?, string?)
    if type(raw) ~= "table" then return nil, "preflight report must be an object" end
    local value = raw
    local allowed: {[string]: boolean} = {schema_revision = true, plan_digest = true, destination_node = true,
        base_revision = true, policy_digest = true, ready = true, diagnostics = true, pending_migrations = true}
    for name in pairs(value) do if type(name) ~= "string" or not allowed[name] then return nil, "preflight report has an unknown field" end end
    if value.schema_revision ~= "bee.governance-preflight@1" or type(value.plan_digest) ~= "string" or not digest(value.plan_digest)
        or type(value.destination_node) ~= "string" or not identifier(value.destination_node) or type(value.base_revision) ~= "number"
        or value.base_revision ~= math.floor(value.base_revision) or (value.base_revision) < 0
        or type(value.policy_digest) ~= "string" or not digest(value.policy_digest)
        or type(value.ready) ~= "boolean" or type(value.diagnostics) ~= "table" or type(value.pending_migrations) ~= "table" then
        return nil, "preflight report is malformed"
    end
    local diagnostics: {Diagnostic} = {}
    local diagnostic_count = 0
    for key in pairs(value.diagnostics) do
        if type(key) ~= "number" or key ~= math.floor(key) or key < 1 then return nil, "preflight diagnostics must be a dense list" end
        diagnostic_count = diagnostic_count + 1
    end
    if diagnostic_count > 128 then return nil, "preflight diagnostics exceed bound" end
    for index = 1, diagnostic_count do
        local raw_diagnostic = (value.diagnostics)[index]
        if type(raw_diagnostic) ~= "table" then return nil, "preflight diagnostic is malformed" end
        local item = raw_diagnostic
        for name in pairs(item) do if name ~= "code" and name ~= "target" and name ~= "message" and name ~= "remedy" then return nil, "preflight diagnostic has an unknown field" end end
        if type(item.code) ~= "string" or not identifier(item.code) or type(item.target) ~= "string" or #item.target > 512
            or type(item.message) ~= "string" or #item.message > 2048 or type(item.remedy) ~= "string" or #item.remedy > 2048 then
            return nil, "preflight diagnostic is malformed"
        end
        diagnostics[index] = {code = item.code, target = item.target, message = item.message, remedy = item.remedy}
    end
    if value.ready ~= (diagnostic_count == 0) then return nil, "preflight readiness does not match diagnostics" end
    local pending: {string} = {}
    local pending_count = 0
    for key in pairs(value.pending_migrations) do
        if type(key) ~= "number" or key ~= math.floor(key) or key < 1 then return nil, "pending migrations must be a dense list" end
        pending_count = pending_count + 1
    end
    if pending_count > 128 then return nil, "pending migrations exceed bound" end
    local prior = ""
    for index = 1, pending_count do
        local item = (value.pending_migrations)[index]
        if type(item) ~= "string" or #item == 0 or #item > 400 or item <= prior then return nil, "pending migrations are malformed" end
        pending[index], prior = item, item
    end
    return {schema_revision = "bee.governance-preflight@1", plan_digest = value.plan_digest,
        destination_node = value.destination_node, base_revision = math.floor(value.base_revision),
        policy_digest = value.policy_digest, ready = value.ready,
        diagnostics = diagnostics, pending_migrations = pending}, nil
end

function M.encode_report(raw: unknown): (string?, string?, string?)
    local report, report_error = normalize_report(raw)
    if not report then return nil, nil, report_error end
    local bytes, encode_error = canonical.encode(report, 131072)
    if not bytes or #bytes > 131072 then return nil, nil, encode_error or "preflight report exceeds bound" end
    local measured, measure_error = hash.sha256(bytes)
    if not measured then return nil, nil, tostring(measure_error) end
    return bytes, measured, nil
end

function M.decode_report(bytes_raw: unknown, digest_raw: unknown): (Report?, string?)
    if type(bytes_raw) ~= "string" or #bytes_raw == 0 or #bytes_raw > 131072 then return nil, "preflight report bytes exceed bound" end
    if type(digest_raw) ~= "string" or not digest(digest_raw) then return nil, "preflight report digest is malformed" end
    local bytes: string = bytes_raw
    local measured, measure_error = hash.sha256(bytes)
    if not measured or measure_error or measured ~= digest_raw then return nil, "preflight report digest does not match bytes" end
    local decoded, decode_error = json.decode(bytes)
    if decode_error then return nil, "preflight report bytes are not JSON" end
    local report, report_error = normalize_report(decoded)
    if not report then return nil, report_error end
    local canonical_bytes, encode_error = canonical.encode(report, 131072)
    if not canonical_bytes or canonical_bytes ~= bytes then return nil, encode_error or "preflight report bytes are not canonical" end
    return report, nil
end
local CANDIDATE_LIMIT = 1048576
local function dense_count(raw: unknown, label: string, maximum: integer): (integer?, string?)
    if type(raw) ~= "table" then return nil, label .. " must be a list" end
    local count = 0
    for key in pairs(raw) do
        if type(key) ~= "number" or key ~= math.floor(key) or (key) < 1 then return nil, label .. " must be a dense list" end
        count = count + 1
    end
    if count > maximum then return nil, label .. " exceeds its bound" end
    for index = 1, count do
        if (raw)[index] == nil then return nil, label .. " must be a dense list" end
    end
    return count, nil
end
local function identifiers(raw: unknown, label: string, maximum: integer): ({string}?, string?)
    local count, count_error = dense_count(raw, label, maximum)
    if not count then return nil, count_error end
    local result: {string} = {}
    for index = 1, count do
        local value = (raw)[index]
        if type(value) ~= "string" or not identifier(value) then return nil, label .. " has a malformed value" end
        result[index] = value
    end
    return result, nil
end
local function only(value: {[string]: unknown}, allowed: {[string]: boolean}, label: string): string?
    for name in pairs(value) do
        if type(name) ~= "string" or not allowed[name] then return label .. " has an unknown field" end
    end
    return nil
end
local function candidate_parameters(raw: unknown): ({[string]: string | {string}}?, string?)
    if type(raw) ~= "table" then return nil, "capability request parameters are malformed" end
    local result: {[string]: string | {string}} = {}
    local count = 0
    for key, value in pairs(raw) do
        if type(key) ~= "string" or not identifier(key) then
            return nil, "capability request parameter name is malformed"
        end
        count = count + 1
        if count > 8 then return nil, "capability request parameters exceed bound" end
        if type(value) == "string" then
            if #value == 0 or #value > 160 or value:find("%c") then
                return nil, "capability request parameter value is malformed"
            end
            result[key] = value
        else
            local rows, rows_error = identifiers(value, "capability request parameter values", 16)
            if not rows or #rows == 0 then return nil, rows_error or "capability request parameter values are malformed" end
            local previous = ""
            for _, item in ipairs(rows) do
                if item <= previous then return nil, "capability request parameter values are not sorted and distinct" end
                previous = item
            end
            result[key] = rows
        end
    end
    return result, nil
end
local function candidate_artifacts(raw: unknown): ({Artifact}?, string?)
    local count, count_error = dense_count(raw, "candidate artifacts", 32)
    if not count then return nil, count_error end
    local allowed: {[string]: boolean} = {component = true, version = true, digest = true,
        dependencies = true, namespaces = true}
    local result: {Artifact} = {}
    for index = 1, count do
        local row = (raw)[index]
        if type(row) ~= "table" then return nil, "candidate artifact is malformed" end
        local item = row
        local extra = only(item, allowed, "candidate artifact")
        if extra then return nil, extra end
        local dependencies, dependencies_error = identifiers(item.dependencies, "artifact dependencies", 32)
        if not dependencies then return nil, dependencies_error end
        local namespaces, namespaces_error = identifiers(item.namespaces, "artifact namespaces", 64)
        if not namespaces then return nil, namespaces_error end
        if #namespaces == 0 then return nil, "candidate artifact declares no namespace" end
        if type(item.component) ~= "string" or not identifier(item.component)
            or type(item.version) ~= "string" or not identifier(item.version)
            or type(item.digest) ~= "string" or not digest(item.digest) then
            return nil, "candidate artifact is malformed"
        end
        result[index] = {component = item.component, version = item.version,
            digest = item.digest, dependencies = dependencies, namespaces = namespaces}
    end
    if #result < 1 then return nil, "candidate declares no artifact" end
    return result, nil
end
local function candidate_entries(raw: unknown): ({Entry}?, string?)
    local count, count_error = dense_count(raw, "candidate entries", 512)
    if not count then return nil, count_error end
    local allowed: {[string]: boolean} = {id = true, kind = true, package = true, digest = true,
        references = true, auto_start = true, grants = true, modules = true,
        config_objects = true, config_lists = true, config_empty = true,
        security_actor = true, security_groups = true, application_checkpoint_invalid = true, application_problem = true,
        application_unplaced = true, load_error = true, groups = true, binding_default = true, binding_methods = true,
        meta_type = true, application_role = true, meta_command = true, application_ref = true, claims = true, launch_authority = true, policy_ref = true}
    local result: {Entry} = {}
    for index = 1, count do
        local row = (raw)[index]
        if type(row) ~= "table" then return nil, "candidate entry is malformed" end
        local item = row
        local extra = only(item, allowed, "candidate entry")
        if extra then return nil, extra end
        local references, references_error = identifiers(item.references, "entry references", 64)
        if not references then return nil, references_error end
        local grants, grants_error = identifiers(item.grants, "entry grants", 32)
        if not grants then return nil, grants_error end
        local modules, modules_error = identifiers(item.modules, "entry modules", 32)
        if not modules then return nil, modules_error end
        local config_objects, objects_error = identifiers(item.config_objects, "entry config objects", 32)
        if not config_objects then return nil, objects_error end
        local config_lists, lists_error = identifiers(item.config_lists, "entry config lists", 32)
        if not config_lists then return nil, lists_error end
        local config_empty, empty_error = identifiers(item.config_empty, "entry config empty fields", 32)
        if not config_empty then return nil, empty_error end
        if type(item.id) ~= "string" or not identifier(item.id)
            or type(item.kind) ~= "string" or not identifier(item.kind)
            or type(item.package) ~= "string" or not identifier(item.package)
            or type(item.digest) ~= "string" or not digest(item.digest)
            or type(item.auto_start) ~= "boolean"
            or (item.security_actor ~= nil and type(item.security_actor) ~= "boolean")
            or (item.security_groups ~= nil and type(item.security_groups) ~= "boolean")
            or (item.application_checkpoint_invalid ~= nil and type(item.application_checkpoint_invalid) ~= "boolean")
            or (item.application_problem ~= nil and (type(item.application_problem) ~= "string" or #item.application_problem > 512))
            or (item.application_unplaced ~= nil and type(item.application_unplaced) ~= "boolean")
            or (item.load_error ~= nil and (type(item.load_error) ~= "string" or #item.load_error > 2048)) then
            return nil, "candidate entry is malformed"
        end
        local entry: Entry = {id = item.id, kind = item.kind, package = item.package,
            digest = item.digest, references = references, auto_start = item.auto_start,
            grants = grants, modules = modules, config_objects = config_objects, config_lists = config_lists,
            config_empty = config_empty}
        local measured = entry
        if item.load_error ~= nil then measured.load_error = item.load_error end
        if item.security_actor ~= nil then measured.security_actor = item.security_actor end
        if item.security_groups ~= nil then measured.security_groups = item.security_groups end
        if item.application_checkpoint_invalid ~= nil then measured.application_checkpoint_invalid = item.application_checkpoint_invalid end
        if item.application_problem ~= nil then measured.application_problem = item.application_problem end
        if item.application_unplaced ~= nil then measured.application_unplaced = item.application_unplaced end
        if item.groups ~= nil then
            local groups, groups_error = identifiers(item.groups, "policy groups", 32)
            if not groups or #groups == 0 then return nil, groups_error or "policy groups are empty" end
            measured.groups = groups
        end
        if item.meta_type ~= nil then
            if type(item.meta_type) ~= "string" or not identifier(item.meta_type) then return nil, "candidate entry is malformed" end
            measured.meta_type = item.meta_type
        end
        if item.policy_ref ~= nil then
            if type(item.policy_ref) ~= "string" or not identifier(item.policy_ref) then return nil, "candidate entry is malformed" end
            measured.policy_ref = item.policy_ref
        end
        if item.launch_authority ~= nil then
            local fields, fields_error = identifiers(item.launch_authority, "launch authority", 16)
            if not fields or #fields == 0 then return nil, fields_error or "launch authority is empty" end
            measured.launch_authority = fields
        end
        if item.claims ~= nil then
            local claims, claims_error = identifiers(item.claims, "entry claims", 32)
            if not claims or #claims == 0 then return nil, claims_error or "entry claims are empty" end
            measured.claims = claims
        end
        if item.application_role ~= nil then
            if item.application_role ~= true then return nil, "candidate entry is malformed" end
            measured.application_role = true
        end
        if item.meta_command ~= nil then
            if item.meta_command ~= true then return nil, "candidate entry is malformed" end
            measured.meta_command = true
        end
        if item.application_ref ~= nil then
            if type(item.application_ref) ~= "string" or not identifier(item.application_ref) then return nil, "candidate entry is malformed" end
            measured.application_ref = item.application_ref
        end
        if item.binding_default ~= nil then
            if item.binding_default ~= true then return nil, "candidate entry is malformed" end
            measured.binding_default = true
        end
        if item.binding_methods ~= nil then
            local methods, methods_error = dense_count(item.binding_methods, "binding methods", 256)
            if not methods or methods == 0 then return nil, methods_error or "binding methods are empty" end
            local pairs_list: {string} = {}
            for position = 1, methods do
                local pair = (item.binding_methods)[position]
                if type(pair) ~= "string" or not pair:match("^[^%s:]+:[^%s]+ [^%s:]+:[^%s]+$") then return nil, "binding method is malformed" end
                pairs_list[position] = pair
            end
            measured.binding_methods = pairs_list
        end
        result[index] = entry
    end
    return result, nil
end
local function candidate_requirements(raw: unknown): ({Requirement}?, string?)
    local count, count_error = dense_count(raw, "candidate requirements", 128)
    if not count then return nil, count_error end
    local allowed: {[string]: boolean} = {id = true, package = true, value = true,
        expected_kind = true, targets = true, configuration_digest = true}
    local result: {Requirement} = {}
    for index = 1, count do
        local row = (raw)[index]
        if type(row) ~= "table" then return nil, "candidate requirement is malformed" end
        local item = row
        if item.capability_request ~= nil then
            return nil, "stored candidate requests capabilities through ns.requirement entries, which this host no longer reads;"
                .. " install the application again so the person reviews its meta.application.capabilities"
        end
        local extra = only(item, allowed, "candidate requirement")
        if extra then return nil, extra end
        local targets, targets_error = identifiers(item.targets, "requirement targets", 64)
        if not targets then return nil, targets_error end
        if type(item.id) ~= "string" or not identifier(item.id)
            or type(item.package) ~= "string" or not identifier(item.package)
            or (item.value ~= nil and (type(item.value) ~= "string" or not identifier(item.value)))
            or (item.expected_kind ~= nil and (type(item.expected_kind) ~= "string" or not identifier(item.expected_kind))) then
            return nil, "candidate requirement is malformed"
        end
        if item.configuration_digest ~= nil and (type(item.configuration_digest) ~= "string"
            or not digest(item.configuration_digest) or item.value ~= nil or item.expected_kind ~= nil) then
            return nil, "configuration evidence is malformed"
        end
        local requirement: Requirement = {id = item.id, package = item.package,
            value = item.value, expected_kind = item.expected_kind, targets = targets,
            configuration_digest = item.configuration_digest}
        result[index] = requirement
    end
    return result, nil
end
local function candidate_capabilities(raw: unknown): ({CapabilityRequest}?, string?)
    local count, count_error = dense_count(raw, "candidate capabilities", 64)
    if not count then return nil, count_error end
    local allowed: {[string]: boolean} = {application = true, package = true, capability = true, parameters = true,
        reason = true, catalog_revision = true, template_revision = true}
    local result: {CapabilityRequest} = {}
    for index = 1, count do
        local row = (raw)[index]
        if type(row) ~= "table" then return nil, "capability request is malformed" end
        local value = row
        local extra = only(value, allowed, "capability request")
        if extra then return nil, extra end
        if type(value.application) ~= "string" or not identifier(value.application)
            or type(value.package) ~= "string" or not identifier(value.package)
            or type(value.capability) ~= "string" or not (value.capability):match("^[a-z][a-z0-9_.-]*$")
            or type(value.reason) ~= "string" or #value.reason == 0 or #value.reason > 512
            or (value.reason):find("%c")
            or type(value.catalog_revision) ~= "number" or value.catalog_revision < 1
            or value.catalog_revision ~= math.floor(value.catalog_revision)
            or type(value.template_revision) ~= "number" or value.template_revision < 1
            or value.template_revision ~= math.floor(value.template_revision)
            or type(value.parameters) ~= "table" then return nil, "capability request is malformed" end
        local parameters, parameters_error = candidate_parameters(value.parameters)
        if not parameters then return nil, parameters_error end
        result[index] = {application = value.application, package = value.package, capability = value.capability,
            parameters = parameters, reason = value.reason, catalog_revision = math.floor(value.catalog_revision),
            template_revision = math.floor(value.template_revision)}
    end
    return result, nil
end
local function candidate_migrations(raw: unknown): ({Migration}?, string?)
    local count, count_error = dense_count(raw, "candidate migrations", 128)
    if not count then return nil, count_error end
    local allowed: {[string]: boolean} = {id = true, target_db = true, checksum = true, ordinal = true}
    local result: {Migration} = {}
    for index = 1, count do
        local row = (raw)[index]
        if type(row) ~= "table" then return nil, "candidate migration is malformed" end
        local item = row
        local extra = only(item, allowed, "candidate migration")
        if extra then return nil, extra end
        if type(item.id) ~= "string" or not identifier(item.id)
            or type(item.target_db) ~= "string" or not identifier(item.target_db)
            or type(item.checksum) ~= "string" or not digest(item.checksum)
            or type(item.ordinal) ~= "number" or item.ordinal ~= math.floor(item.ordinal)
            or (item.ordinal) < 1 then
            return nil, "candidate migration is malformed"
        end
        result[index] = {id = item.id, target_db = item.target_db,
            checksum = item.checksum, ordinal = math.floor(item.ordinal)}
    end
    return result, nil
end
local function normalize_candidate(raw: unknown): (Candidate?, string?)
    if type(raw) ~= "table" then return nil, "candidate must be an object" end
    local value = raw
    local allowed: {[string]: boolean} = {destination_node = true, source_node = true, base_revision = true,
        base_digest = true, artifacts = true, entries = true, requirements = true, capabilities = true, migrations = true}
    local extra = only(value, allowed, "candidate")
    if extra then return nil, extra end
    if type(value.destination_node) ~= "string" or type(value.destination_node) ~= "string" or not identifier(value.destination_node)
        or type(value.source_node) ~= "string" or not identifier(value.source_node)
        or type(value.base_revision) ~= "number" or value.base_revision ~= math.floor(value.base_revision)
        or (value.base_revision) < 0
        or type(value.base_digest) ~= "string" or not digest(value.base_digest) then
        return nil, "candidate identity is malformed"
    end
    local artifacts, artifacts_error = candidate_artifacts(value.artifacts)
    if not artifacts then return nil, artifacts_error end
    local entries, entries_error = candidate_entries(value.entries)
    if not entries then return nil, entries_error end
    local requirements, requirements_error = candidate_requirements(value.requirements)
    if not requirements then return nil, requirements_error end
    local capabilities: {CapabilityRequest}? = nil
    if value.capabilities ~= nil then
        local decoded, capabilities_error = candidate_capabilities(value.capabilities)
        if not decoded or #decoded == 0 then return nil, capabilities_error or "candidate capabilities are empty" end
        capabilities = decoded
    end
    local migrations, migrations_error = candidate_migrations(value.migrations)
    if not migrations then return nil, migrations_error end
    return {destination_node = value.destination_node, source_node = value.source_node,
        base_revision = math.floor(value.base_revision), base_digest = value.base_digest,
        artifacts = artifacts, entries = entries, requirements = requirements, capabilities = capabilities,
        migrations = migrations}, nil
end

-- The stored candidate is review evidence, never authority: this decoder
-- answers for the exact bytes a plan was measured over and refuses anything
-- that does not re-encode to them.
function M.decode_candidate(bytes_raw: unknown, digest_raw: unknown): (Candidate?, string?)
    if type(bytes_raw) ~= "string" or #bytes_raw == 0 or #bytes_raw > CANDIDATE_LIMIT then return nil, "candidate bytes exceed bound" end
    if type(digest_raw) ~= "string" or not digest(digest_raw) then return nil, "candidate digest is malformed" end
    local bytes: string = bytes_raw
    local measured, measure_error = hash.sha256(bytes)
    if not measured or measure_error or measured ~= digest_raw then return nil, "candidate digest does not match bytes" end
    local decoded, decode_error = json.decode(bytes)
    if decode_error then return nil, "candidate bytes are not JSON" end
    local candidate, candidate_error = normalize_candidate(decoded)
    if not candidate then return nil, candidate_error end
    local canonical_bytes, encode_error = canonical.encode(candidate, CANDIDATE_LIMIT)
    if not canonical_bytes or canonical_bytes ~= bytes then return nil, encode_error or "candidate bytes are not canonical" end
    return candidate, nil
end
-- Context is supplied by an authorized destination adapter, never decoded from
-- a remote plan as authority. Every suggested remedy requires a NEW candidate.
function M.check(candidate: Candidate, context: Context): (Report?, string?)
    if #candidate.artifacts == 0 or #candidate.artifacts > 32 or #candidate.entries > 512
        or #candidate.requirements > 128 or #(candidate.capabilities or {}) > 64 or #candidate.migrations > 128 then return nil, "candidate exceeds preflight bounds" end
    if not identifier(candidate.destination_node) or not identifier(candidate.source_node)
        or candidate.base_revision < 0 or candidate.base_revision > 9007199254740991
        or not digest(candidate.base_digest) or not digest(context.registry_digest)
        or not digest(context.policy_digest) then return nil, "invalid candidate or host measurement" end
    local encoded, encode_error = canonical.encode(candidate, 262144)
    if not encoded or #encoded > 262144 then return nil, encode_error or "candidate exceeds encoded bound" end
    local diagnostics: {Diagnostic} = {}
    local function issue(code: string, target: string, message: string, remedy: string)
        local next_step = remedy
        if not remedy:find("request capability ", 1, true) then
            next_step = "No app capability grants this change. Next step: " .. remedy
        end
        if #diagnostics < 128 then diagnostics[#diagnostics + 1] = {code = code, target = target,
            message = "App tried " .. target .. ": " .. message .. ".", remedy = next_step} end
    end
    -- The trust map comes from the host, never from the plan. The kernel is
    -- every definition the manifest names plus the code and wiring those
    -- definitions reference transitively in the current and installed state.
    local manifest, manifest_error = protected_kernel.decode(context.protected)
    if not manifest then return nil, manifest_error end
    local kernel: {[string]: boolean} = {}
    local pending_kernel: {string} = {}
    local missing_dependency: string? = nil
    local function state(id: string): StateEntry?
        return context.entries[id] or (context.installed_entries and context.installed_entries[id]) or nil
    end
    local function protect(id: string)
        if kernel[id] or not state(id) then return end
        local namespace = id:match("^([^:]+):")
        if context.super_edit == true and namespace and context.namespaces[namespace] == true
            and protected_kernel.opened(manifest, id)
            and not protected_kernel.names(manifest, id) then return end
        kernel[id] = true
        pending_kernel[#pending_kernel + 1] = id
    end
    for id in pairs(context.entries) do if protected_kernel.names(manifest, id) then protect(id) end end
    for id in pairs(context.installed_entries or {}) do if protected_kernel.names(manifest, id) then protect(id) end end
    while #pending_kernel > 0 do
        local id = pending_kernel[#pending_kernel]
        pending_kernel[#pending_kernel] = nil
        local function follow(item: StateEntry?)
            if item and protected_kernel.follows(item.kind) then
                for _, reference in ipairs(item.references) do
                    if not state(reference) then missing_dependency = reference end
                    protect(reference)
                end
            end
        end
        follow(context.entries[id])
        follow(context.installed_entries and context.installed_entries[id])
    end
    if missing_dependency then return nil, "protected kernel dependency is unavailable: " .. missing_dependency end
    local function guarded(id: string): boolean
        return kernel[id] == true or protected_kernel.names(manifest, id)
    end
    -- A package that owns kernel definitions in the base, or kernel code in
    -- the overlay being replaced, cannot be updated: the complete-set update
    -- would replace or remove them. Host records the materializer composes
    -- into an application's own overlay are regenerated by the host and do
    -- not make that application part of the kernel.
    local kernel_packages: {[string]: boolean} = {}
    for id in pairs(kernel) do
        local base = context.entries[id]
        local overlay = context.installed_entries and context.installed_entries[id] or nil
        if base then kernel_packages[base.package] = true
        elseif overlay and protected_kernel.follows(overlay.kind) then kernel_packages[overlay.package] = true end
    end
    local PROTECTED_REMEDY = "put the app in its own app.<overlay> namespace; protected Bee code changes only through a person-confirmed native upgrade"
    if candidate.destination_node ~= context.node_id then issue("WRONG_DESTINATION", candidate.destination_node, "plan is for another owner", "replan at the destination") end
    if candidate.base_revision ~= context.registry_revision then issue("STALE_BASE", tostring(candidate.base_revision), "registry changed since resolution", "resolve again and request new approval") end
    if candidate.base_digest ~= context.registry_digest then issue("STALE_BASE", "composed-registry", "registry content or overlays changed since resolution", "resolve again against the current composed registry") end
    if not context.exact_expansion then issue("RUNTIME_GATE", "resolution", "runtime has not measured the exact publishable closure", "resolve through a verified expansion adapter") end
    local artifacts: {[string]: Artifact} = {}
    local namespace_owners: {[string]: string} = {}
    local shared_namespaces: {[string]: boolean} = {}
    for _, item in ipairs(candidate.artifacts) do
        if not identifier(item.component) or not identifier(item.version) or not digest(item.digest)
            or #item.dependencies > 32 or #item.namespaces == 0 or #item.namespaces > 64 then return nil, "invalid artifact measurement" end
        if artifacts[item.component] then issue("DUPLICATE_PACKAGE", item.component, "closure contains competing package selections", "resolve all incoming constraints together") end
        if not context.packages[item.component] then issue("PACKAGE_DENIED", item.component, "package is outside host policy", "use the component selected for this overlay by the host; ask the person for host policy review if that component must change") end
        if kernel_packages[item.component] then
            issue("PROTECTED_KERNEL", item.component, "package owns protected kernel definitions or their dependencies", PROTECTED_REMEDY)
        end
        artifacts[item.component] = item
        for _, namespace in ipairs(item.namespaces) do
            if not identifier(namespace) or namespace:find(":", 1, true) then return nil, "invalid owned namespace" end
            if namespace_owners[namespace] then issue("NAMESPACE_COLLISION", namespace, "namespace has duplicate ownership declarations", "declare each namespace under exactly one package") end
            namespace_owners[namespace] = item.component
            if not context.namespaces[namespace] then issue("NAMESPACE_DENIED", namespace, "declared namespace is outside host policy", "use app.<overlay> and its child namespaces; ask the person for host policy review for host-owned code") end
        end
    end
    for id, item in pairs(context.entries) do
        local namespace = id:match("^([^:]+):[^:]+$")
        local owner = namespace and namespace_owners[namespace] or nil
        if owner and owner ~= item.package then shared_namespaces[namespace] = true end
        if owner and owner ~= item.package
            and not (context.super_edit == true and namespace and context.namespaces[namespace] == true) then issue("NAMESPACE_COLLISION", id, "existing namespace belongs to another package", "choose a namespace not owned by another package") end
    end
    for _, item in ipairs(candidate.artifacts) do
        for _, dependency in ipairs(item.dependencies) do
            if not artifacts[dependency] then issue("UNRESOLVED_DEPENDENCY", dependency, "dependency is missing from measured closure", "resolve the full transitive graph") end
        end
    end
    local final: {[string]: StateEntry} = {}
    for id, item in pairs(context.entries) do final[id] = item end
    -- The selected private overlay is deliberately absent from `entries`: it
    -- cannot be part of the external-base approval digest or applying the
    -- approved overlay would invalidate its own evidence. It is still part of
    -- the installed state this complete-set update replaces, so retain it for
    -- final-state reference validation only.
    local installed: {[string]: Entry} = context.installed_entries or {}
    for id, item in pairs(installed) do final[id] = item end
    -- Updates replace the complete owned set; removed definitions do not remain
    -- available merely because they existed in the pre-update registry.
    for id, item in pairs(final) do if artifacts[item.package] then final[id] = nil end end
    local seen: {[string]: boolean} = {}
    for _, item in ipairs(candidate.entries) do
        if not identifier(item.id) or not identifier(item.kind) or not digest(item.digest) or #item.references > 64
            or #item.grants > 32 or #item.modules > 32 then return nil, "invalid entry measurement" end
        if seen[item.id] then issue("DUPLICATE_ENTRY", item.id, "candidate defines an entry twice", "remove the conflicting definition") end
        seen[item.id] = true
        if guarded(item.id) then
            issue("PROTECTED_KERNEL", item.id, "entry is a protected kernel definition or one of its dependencies", PROTECTED_REMEDY)
        end
        local namespace = item.id:match("^([^:]+):[^:]+$")
        if not namespace or not context.namespaces[namespace] then issue("NAMESPACE_DENIED", item.id, "entry namespace is outside host policy", "choose an explicitly admitted namespace") end
        if namespace and namespace_owners[namespace] ~= item.package then issue("NAMESPACE_OWNER", item.id, "entry namespace is not declared by its package", "include the exact child namespace in the package ownership manifest") end
        if not artifacts[item.package] then issue("UNKNOWN_OWNER", item.id, "entry is not owned by the measured package closure", "repair the ownership manifest") end
        if not context.kinds[item.kind] then issue("KIND_DENIED", item.id, "entry kind is outside host policy", "use the starter app entry kinds; remove this entry or ask the person for host policy review") end
        for _, field in ipairs(item.launch_authority or {}) do
            issue("AUTHORITY_DENIED", item.id, "launch policy sets " .. field .. ", which reaches beyond the driver's own program",
                "remove " .. field .. "; a delivered driver runs the executables its policy names and nothing of the host's")
        end
        for _, claim in ipairs(item.claims or {}) do
            local holder = context.claims and context.claims[claim] or nil
            if holder and holder ~= item.package then
                issue("IDENTITY_DENIED", item.id, "takes " .. claim .. ", which " .. (holder == "" and "Bee" or holder) .. " holds",
                    "choose an identity of the package's own")
            end
        end
        local refusal = policy_groups.refusal(item.id, item.groups or {}, function(group_namespace: string): boolean
            return namespace_owners[group_namespace] == item.package and not shared_namespaces[group_namespace]
        end)
        if refusal then
            issue("GROUP_DENIED", item.id, refusal, "join only groups in the package's own namespaces; the host places applications in its groups")
        end
        local selectors = item
        if item.load_error then
            issue("LUA_LOAD_FAILED", item.id, item.load_error, "fix the Lua source at the reported location and freeze a new version")
        end
        if item.application_checkpoint_invalid == true then
            issue("APPLICATION_DESCRIPTOR", item.id, "the desktop cannot open this application: "
                .. (item.application_problem or "meta.application is not a valid application declaration"),
                "fix that field of meta.application and freeze a new version")
        end
        if item.application_unplaced == true then
            issue("APPLICATION_MENU", item.id, "application names no menu, so the person has no way to open it",
                "list a bee.menu entry in meta.application.menus, such as bee.shell:apps_menu for the Start panel's Apps menu")
        end
        if selectors.security_actor == true or selectors.security_groups == true then
            issue("SECURITY_DENIED", item.id, "application content selects an actor or security groups",
                "remove security.actor and security.groups; the host selects application identity")
        end
        for _, grant in ipairs(item.grants) do
            if not context.grants[grant] then issue("GRANT_DENIED", item.id, "unadmitted security policy " .. grant, "remove this direct policy reference; list the needed capability in the application's meta.application.capabilities instead (read docs/app_capabilities for exact names)") end
        end
        for _, module in ipairs(item.modules) do
            if not context.modules[module] then
                local authorizing = context.module_capabilities and context.module_capabilities[module] or nil
                local remedy = "remove " .. module .. " from data.modules and use the app SDK or an owner operation through an approved capability; read docs/app_capabilities"
                if module == "registry" then
                    remedy = "remove registry from data.modules. For installed components, use the agent's components tool with operation installed (its host policy grants bee.hub.read). Apps can request hub.manage for Hub reads and changes; no read-only app capability exists"
                elseif module == "env" then
                    remedy = "remove env from data.modules; request workspace.files.read for a bounded workspace folder or app.database for an isolated app database"
                elseif module == "security" then
                    remedy = "remove security from data.modules; list the needed capability in the application's meta.application.capabilities and let the host assign the app's identity and policies"
                end
                if authorizing and #authorizing > 0 then
                    remedy = "request capability " .. table.concat(authorizing, " or ")
                        .. " by listing {capability, parameters, reason} in the application's meta.application.capabilities, so the person can approve it; or remove the module"
                end
                issue("MODULE_DENIED", item.id, "unadmitted runtime module " .. module, remedy)
            end
        end
        local config_objects, config_lists = item.config_objects, item.config_lists
        local config_empty = item.config_empty
        if config_objects == nil or config_lists == nil or config_empty == nil then return nil, "invalid entry measurement" end
        local wants_list = CONFIG_LISTS[item.kind]
        local wants_object = CONFIG_OBJECTS[item.kind]
        if wants_list then
            for _, field in ipairs(config_objects) do
                if wants_list[field] then
                    issue("CONFIG_SHAPE", item.id, "configuration field " .. field .. " reaches the destination as an object, not a list",
                        "declare " .. field .. " with its values, or omit it")
                end
            end
        end
        if wants_object then
            for _, field in ipairs(config_lists) do
                if wants_object[field] then
                    issue("CONFIG_SHAPE", item.id, "configuration field " .. field .. " reaches the destination as a list, not an object",
                        "declare " .. field .. " as named values, or omit it")
                end
            end
        end
        if wants_list or wants_object then
            for _, field in ipairs(config_empty) do
                if (wants_list and wants_list[field]) or (wants_object and wants_object[field]) then
                    issue("CONFIG_SHAPE", item.id, "configuration field " .. field .. " is empty and reaches the destination as neither shape",
                        "omit " .. field)
                end
            end
        end
        local existing = context.entries[item.id]
        local shadow = context.super_edit == true and namespace and context.namespaces[namespace] == true
        if existing and (existing.kind ~= item.kind or (existing.package ~= item.package and not shadow)) then
            issue("ENTRY_COLLISION", item.id, "entry ownership or kind would change", "choose a nonconflicting destination")
        end
        if item.auto_start and not context.auto_start then
            issue("AUTO_START_DENIED", item.id, "entry starts itself outside the application lifecycle and host policy admits no auto start",
                "remove lifecycle.auto_start; the application starts its work when it is opened")
        end
        if item.auto_start and #candidate.migrations > 0 and not context.migration_barrier then
            issue("MIGRATION_BARRIER_REQUIRED", item.id, "service can activate before its schema is ready", "declare a supported post-migration activation barrier")
        end
        final[item.id] = item
    end
    -- A destination composes part of its own registry out of band, so the base
    -- carries references whose targets the host supplies or withholds. This
    -- plan answers for the references it defines and for base references whose
    -- targets it removes; a target already absent before the plan is the
    -- destination's standing state and is diagnosed where it is owned.
    for id, item in pairs(final) do
        for _, reference in ipairs(item.references) do
            if not final[reference] and (seen[id] or context.entries[reference] ~= nil
                or installed[reference] ~= nil) then
                issue("DANGLING_REFERENCE", id, "missing final-state target " .. reference, "repair the reference or include its target")
            end
        end
    end
    -- Incoming content declares only the platform vocabulary the host admits.
    -- An opener of a contract runs its binding's methods under the opener's
    -- authority, so a binding routes a contract only to its package's own
    -- functions or to those the contract's owner ships.
    for _, item in ipairs(candidate.entries) do
        local policy = item.policy_ref and final[item.policy_ref] or nil
        if policy and policy.package ~= item.package then
            issue("AUTHORITY_DENIED", item.id, "launch definition runs under " .. tostring(item.policy_ref) .. ", a launch policy of another owner",
                "name the package's own launch policy")
        end
        local facts = {meta_type = item.meta_type, command = item.meta_command == true, application_ref = item.application_ref,
            role = item.application_role == true, binding_default = item.binding_default == true}
        for _, problem in ipairs(incoming.problems(facts, context.types, function(ref: string): boolean
            local target = final[ref]
            return target ~= nil and target.package == item.package
        end)) do
            issue(problem.code, item.id, problem.message, "remove it; the authoring guide lists what this kind of content may declare")
        end
        for _, pair in ipairs(item.binding_methods or {}) do
            local contract_id, target = pair:match("^(%S+) (%S+)$")
            local owner = target and final[target] and final[target].package or nil
            local contract_owner = contract_id and final[contract_id] and final[contract_id].package or nil
            if owner and owner ~= item.package and owner ~= contract_owner then
                issue("BINDING_DENIED", item.id, "binding routes " .. tostring(contract_id) .. " to " .. tostring(target)
                    .. ", a function neither its package nor the contract's owner ships", "bind the package's own functions")
            end
        end
    end
    local requirements: {[string]: boolean} = {}
    for _, item in ipairs(candidate.requirements) do
        if not identifier(item.id) or #item.targets > 64 then return nil, "invalid requirement" end
        if requirements[item.id] then issue("DUPLICATE_REQUIREMENT", item.id, "ambiguous requirement identity", "resolve by full requirement identity") end
        requirements[item.id] = true
        if not artifacts[item.package] then issue("UNKNOWN_OWNER", item.id, "requirement is outside measured closure", "repair requirement ownership") end
        if item.configuration_digest then
            local measured = final[item.id]
            if not digest(item.configuration_digest) or item.value or item.expected_kind
                or not measured or measured.kind ~= "ns.requirement" or measured.package ~= item.package then
                issue("CONFIGURATION_DENIED", item.id, "configuration evidence does not match the owned requirement", "resolve the declared configuration again")
            end
        end
        local target = item.value and final[item.value] or nil
        if not target and not item.configuration_digest then issue("MISSING_BINDING", item.id, "requirement has no existing final-state target", "select an explicit destination resource; do not guess from the name")
        elseif target and item.expected_kind and target.kind ~= item.expected_kind then issue("BINDING_KIND", item.id, "resource does not match declared kind", "select a resource of the declared kind") end
        for _, reference in ipairs(item.targets) do
            if guarded(reference) then
                issue("PROTECTED_KERNEL", item.id, "requirement selects into protected kernel definition " .. reference, PROTECTED_REMEDY)
            end
            if final[reference] and final[reference].package ~= item.package then
                if item.configuration_digest then
                    issue("CONFIGURATION_DENIED", item.id, "configuration target is outside its package", "target an owned entry")
                else
                    issue("REQUIREMENT_TARGET_DENIED", item.id, "requirement targets " .. reference .. ", an entry its package does not own",
                        "target only the package's own entries; the runtime writes a requirement's value into its targets")
                end
            end
            if not final[reference] then issue("DANGLING_REQUIREMENT_TARGET", item.id, "missing target entry " .. reference, "repair the package requirement target") end
        end
    end
    for _, request in ipairs(candidate.capabilities or {}) do
        local application = final[request.application]
        if not artifacts[request.package] then
            issue("UNKNOWN_OWNER", request.application, "capability request is outside measured closure", "repair the application's package ownership")
        elseif not application or application.kind ~= "process.lua" or application.package ~= request.package then
            issue("CAPABILITY_REQUEST_DENIED", request.application, "capability " .. request.capability
                .. " is listed by an entry that is not this package's process.lua application",
                "list capabilities in meta.application.capabilities of the package's own bee.application entry")
        end
        if request.capability == "hive.expose" then
            local refs = request.parameters.operations
            for _, ref in ipairs(type(refs) == "table" and refs or {}) do
                local operation = final[ref]
                if not operation or operation.kind ~= "function.lua" or operation.package ~= request.package then
                    issue("CAPABILITY_REQUEST_DENIED", request.application, "hive.expose operation " .. ref .. " is not one of this package's function.lua entries",
                        "expose only the package's own operations")
                end
            end
        end
    end
    local migrations: {[string]: Migration} = {}
    local ordinals: {[string]: boolean} = {}
    local pending: {Migration} = {}
    for _, item in ipairs(candidate.migrations) do
        if not identifier(item.id) or not identifier(item.target_db) or not digest(item.checksum) or item.ordinal < 1 then return nil, "invalid migration measurement" end
        local key = M.migration_key(item)
        local ordinal = item.target_db .. "\n" .. tostring(item.ordinal)
        if migrations[key] or ordinals[ordinal] then issue("MIGRATION_COLLISION", item.id, "duplicate migration identity or order", "append a uniquely ordered migration") end
        migrations[key], ordinals[ordinal] = item, true
        if not context.databases[item.target_db] then issue("DATABASE_DENIED", item.id, "migration database is outside host policy", "select a host-authorized database") end
        local binding = context.database_bindings and context.database_bindings[item.target_db] or nil
        if context.database_bindings ~= nil and not binding then
            issue("MISSING_DATABASE_BINDING", item.id, "migration target has no host database binding", "select an explicit host database binding")
        end
        local database_id = binding and binding.database_id or item.target_db
        local generated_target = context.generated_databases and context.generated_databases[database_id] or nil
        local database = final[database_id]
        local existing_database = context.entries[database_id]
        if generated_target == item.target_db then
            -- The host installs this provisioned store atomically with the
            -- plan; its bytes are pinned by the capability grant record, so
            -- preflight checks only the ceiling and the binding, not a base
            -- definition that cannot exist before first install.
        elseif not database or not database.kind:match("^db%.sql%.") then
            issue("MISSING_DATABASE", item.id, "migration target is not bound to a final-state SQL resource", "bind an existing SQL resource")
        elseif not existing_database or existing_database.kind ~= database.kind
            or existing_database.package ~= database.package or existing_database.digest ~= database.digest then
            issue("DATABASE_REPLACEMENT", item.id, "migration binding does not retain the host database definition", "bind an unchanged host SQL resource")
        end
        local historical = context.applied_databases and context.applied_databases[item.target_db] or nil
        -- A provisioned application database keeps its chain while its
        -- binding stays: the grant record pins its definition.
        local definition_changed = generated_target ~= item.target_db and (not database
            or historical ~= nil and (historical.kind ~= database.kind or historical.package ~= database.package
                or historical.digest ~= database.digest))
        if historical and (historical.database_id ~= database_id
            or historical.table_prefix ~= (binding and binding.table_prefix or nil) or definition_changed) then
            issue("APPLIED_DATABASE_CHANGED", item.id, "applied migration database binding or definition changed",
                "retain the original database binding or use an explicit relocation operation")
        end
        local previous = context.applied[key]
        if previous then
            if previous.checksum ~= item.checksum or previous.ordinal ~= item.ordinal then issue("APPLIED_MIGRATION_CHANGED", item.id, "applied migration body or order changed", "restore the applied migration and append a new one") end
        else pending[#pending + 1] = item end
    end
    for key, item in pairs(context.applied) do
        -- Adapter supplies the applied ledgers belonging to this candidate's
        -- updated packages, not unrelated packages' migration history.
        if not migrations[key] then issue("APPLIED_MIGRATION_REMOVED", item.id, "candidate omits an applied migration", "retain applied migration history") end
    end
    table.sort(diagnostics, function(a: Diagnostic, b: Diagnostic): boolean
        if a.code ~= b.code then return a.code < b.code end
        if a.target ~= b.target then return a.target < b.target end
        return a.message < b.message
    end)
    local measurement = canonical.encode({candidate = candidate, policy_digest = context.policy_digest,
        applied = context.applied, applied_databases = context.applied_databases or {}, protected = manifest}, 262144)
    if not measurement then return nil, "cannot measure plan" end
    local measured, measure_error = hash.sha256(measurement)
    if not measured then return nil, tostring(measure_error) end
    local pending_ids: {string} = {}
    for _, item in ipairs(pending) do pending_ids[#pending_ids + 1] = M.migration_key(item) end
    table.sort(pending_ids)
    return {schema_revision = "bee.governance-preflight@1", plan_digest = measured, destination_node = context.node_id,
        base_revision = candidate.base_revision, policy_digest = context.policy_digest, ready = #diagnostics == 0,
        diagnostics = diagnostics, pending_migrations = pending_ids}, nil
end
return M
