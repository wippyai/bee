-- MIT. Preflight has no runtime-write route; host evidence remains separate.
local test = require("test")
local bounds = require("bounds")
local preflight = require("preflight")
local protected_kernel = require("protected_kernel")
local registry = require("registry")
local canonical = require("canonical")
local artifact = require("artifact")
local hash = require("hash")
local json = require("json")
local SHA = string.rep("a", 64)
local EMPTY_STRINGS: {string} = {}
type Manifest = {revision: integer, super_edit: {string}, entries: {string}}
local KERNEL: Manifest = {revision = 1, super_edit = {},
    entries = {"bee.security.approvals:approver_policies", "bee.gov:protected_kernel", "bee.gov.binding:preflight", "bee.gov.extra:shadow"}}
local function candidate_entry(id: string, kind: string, package: string, digest: string,
    references: {string}): preflight.Entry
    return {id = id, kind = kind, package = package, digest = digest, references = references,
        auto_start = false, grants = EMPTY_STRINGS, modules = EMPTY_STRINGS,
        config_objects = EMPTY_STRINGS, config_lists = EMPTY_STRINGS, config_empty = EMPTY_STRINGS}
end
local function fixture(): (preflight.Candidate, preflight.Context)
    local references: {string} = {}
    local database = candidate_entry("host:db", "db.sql.sqlite", "host", SHA, references)
    database.auto_start = true
    local entries: {[string]: preflight.Entry} = {["host:db"] = database}
    local candidate_entries: {preflight.Entry} = {
        candidate_entry("demo:run", "function.lua", "example/demo", SHA, {"host:db"})}
    local candidate: preflight.Candidate = {destination_node = "node-a", source_node = "node-b", base_revision = 7, base_digest = SHA,
        artifacts = {{component = "example/demo", version = "1.0.0", digest = SHA, dependencies = {}, namespaces = {"demo"}}},
        entries = candidate_entries,
        requirements = {{id = "demo:target_db", package = "example/demo", value = "host:db", expected_kind = "db.sql.sqlite", targets = {"demo:run"}}},
        migrations = {{id = "demo:001", target_db = "host:db", checksum = SHA, ordinal = 1}}}
    local context: preflight.Context = {node_id = "node-a", registry_revision = 7, registry_digest = SHA, policy_digest = SHA,
        packages = {["example/demo"] = true}, namespaces = {demo = true}, kinds = {["function.lua"] = true}, databases = {["host:db"] = true},
        entries = entries, installed_entries = nil,
        applied = {}, grants = {}, modules = {}, exact_expansion = true, migration_barrier = false, auto_start = true,
        protected = KERNEL, host_evidence = {application_admission = {kind = "absent"}, capability = {kind = "absent"}}}
    return candidate, context
end
-- The same host context under another trust map, or none.
local function with_kernel(context: preflight.Context, kernel: Manifest?): preflight.Context
    return {node_id = context.node_id, registry_revision = context.registry_revision,
        registry_digest = context.registry_digest, policy_digest = context.policy_digest,
        packages = context.packages, namespaces = context.namespaces, kinds = context.kinds,
        databases = context.databases, grants = context.grants, modules = context.modules,
        database_bindings = context.database_bindings, entries = context.entries,
        installed_entries = context.installed_entries, applied = context.applied,
        exact_expansion = context.exact_expansion, migration_barrier = context.migration_barrier,
        auto_start = context.auto_start, protected = kernel, host_evidence = context.host_evidence}
end
local function entry_of(id: string): preflight.Entry
    return candidate_entry(id, "library.lua", "example/demo", SHA, EMPTY_STRINGS)
end
local function checked(candidate: preflight.Candidate, context: preflight.Context): preflight.Report
    local result, err = preflight.check(candidate, context)
    if not result then error(tostring(err)) end
    return result
end
local function has(report: preflight.Report, code: string): boolean
    for _, diagnostic in ipairs(report.diagnostics) do if diagnostic.code == code then return true end end
    return false
end
local function define_tests()
    test.describe("Governance preflight", function()
        test.it("admits capabilities listed by the package's application and Hive exposure of its own functions", function()
            local candidate, context = fixture()
            candidate.entries[#candidate.entries + 1] = candidate_entry("demo:app", "process.lua", "example/demo", SHA, {})
            context.kinds["process.lua"] = true
            candidate.capabilities = {{application = "demo:app", package = "example/demo", capability = "hive.expose",
                parameters = {operations = {"demo:run"}, mode = "open", audiences = {"node-b"}}, reason = "Expose the SDK",
                catalog_revision = 6, template_revision = 2}}
            test.is_true(checked(candidate, context).ready)
            candidate.capabilities[1].parameters.operations = {"foreign:run"}
            test.is_true(has(checked(candidate, context), "CAPABILITY_REQUEST_DENIED"))
            candidate.capabilities[1].parameters.operations = {"demo:run"}
            candidate.capabilities[1].application = "demo:run"
            test.is_true(has(checked(candidate, context), "CAPABILITY_REQUEST_DENIED"))
            candidate.capabilities[1].application = "demo:app"
            candidate.capabilities[1].package = "other/package"
            test.is_true(has(checked(candidate, context), "UNKNOWN_OWNER"))
        end)

        test.it("blocks an application that names no menu, since the person has no way to open it", function()
            local candidate, context = fixture()
            candidate.entries[1].application_unplaced = true
            local report = checked(candidate, context)
            test.is_false(report.ready)
            test.is_true(has(report, "APPLICATION_MENU"))
            candidate.entries[1].application_unplaced = false
            test.is_false(has(checked(candidate, context), "APPLICATION_MENU"))
        end)
        test.it("blocks an application whose declaration the desktop cannot open and names the field", function()
            local candidate, context = fixture()
            candidate.entries[1].application_checkpoint_invalid = true
            candidate.entries[1].application_problem = "meta.application.lifetime must be view"
            local report = checked(candidate, context)
            test.is_false(report.ready)
            test.is_true(has(report, "APPLICATION_DESCRIPTOR"))
            test.contains(report.diagnostics[1].message, "meta.application.lifetime must be view")
            candidate.entries[1].application_checkpoint_invalid = false
            candidate.entries[1].application_problem = nil
            test.is_true(checked(candidate, context).ready)
        end)
        test.it("requires explicit child namespace ownership and host admission", function()
            local candidate, context = fixture()
            candidate.entries[1].id = "demo.child:run"
            candidate.requirements[1].targets = {"demo.child:run"}
            context.namespaces["demo.child"] = true
            test.is_true(has(checked(candidate, context), "NAMESPACE_OWNER"))
            candidate.artifacts[1].namespaces = {"demo", "demo.child"}
            test.is_true(checked(candidate, context).ready)
            context.namespaces["demo.child"] = false
            test.is_true(has(checked(candidate, context), "NAMESPACE_DENIED"))
            context.namespaces["demo.child"] = true
            context.entries["demo.child:foreign"] = candidate_entry("demo.child:foreign", "function.lua",
                "other/owner", SHA, EMPTY_STRINGS)
            test.is_true(has(checked(candidate, context), "NAMESPACE_COLLISION"))
        end)
        test.it("refuses a configuration shape the runtime's typed config rejects", function()
            local candidate, context = fixture()
            local function shaped(config: {[string]: unknown})
                local objects, lists, empty = artifact.config_shapes(config)
                if not objects or not lists or not empty then error("measure configuration shapes") end
                candidate.entries[1].config_objects = objects
                candidate.entries[1].config_lists = lists
                candidate.entries[1].config_empty = empty
            end
            shaped({source = "file://run.lua", method = "handle", modules = {json = true}})
            local blocked = checked(candidate, context)
            test.is_false(blocked.ready)
            test.is_true(has(blocked, "CONFIG_SHAPE"))
            -- An empty declared field crosses as neither shape, whichever
            -- allocation it carries.
            shaped({source = "file://run.lua", method = "handle", modules = table.create(1, 0)})
            test.is_true(has(checked(candidate, context), "CONFIG_SHAPE"))
            shaped({source = "file://run.lua", method = "handle", imports = table.create(0, 1)})
            test.is_true(has(checked(candidate, context), "CONFIG_SHAPE"))
            shaped({source = "file://run.lua", method = "handle", modules = {"json"}, imports = {demo = "bee.demo:library"}})
            test.is_true(checked(candidate, context).ready)
            shaped({source = "file://run.lua", method = "handle", modules = {"json"}, imports = {"bee.demo:library"}})
            test.is_true(has(checked(candidate, context), "CONFIG_SHAPE"))
        end)
        test.it("refuses an entry that starts itself where the host admits no auto start", function()
            local candidate, context = fixture()
            context.migration_barrier = true
            candidate.entries[1].auto_start = true
            test.is_true(checked(candidate, context).ready)
            context.auto_start = false
            local refused = checked(candidate, context)
            test.is_false(refused.ready)
            test.is_true(has(refused, "AUTO_START_DENIED"))
            candidate.entries[1].auto_start = false
            test.is_true(checked(candidate, context).ready)
        end)
        test.it("refuses protected kernel edits even under a permissive profile", function()
            local function entry(id: string, package: string, references: {string}): preflight.Entry
                return candidate_entry(id, "library.lua", package, SHA, references)
            end
            local candidate, context = fixture()
            context.entries["bee.gov.binding:preflight"] = entry("bee.gov.binding:preflight", "bee/gov", {"shared.util:bounds"})
            context.entries["shared.util:bounds"] = entry("shared.util:bounds", "bee/shared", {})
            local policies = entry("bee.security.approvals:approver_policies", "bee", {"demo:run"})
            policies.kind = "registry.entry"
            context.entries["bee.security.approvals:approver_policies"] = policies
            local owned = entry("demo:run", "example/demo", {})
            owned.kind = "function.lua"
            context.entries["demo:run"] = owned
            -- A host record naming an application does not make it kernel code.
            test.is_true(checked(candidate, context).ready)
            -- A permissive explicit profile admits every package, namespace and kind.
            context.packages["bee/gov"], context.packages["bee/shared"] = true, true
            context.namespaces["bee.gov"], context.namespaces["bee.gov.extra"] = true, true
            context.namespaces["shared.util"], context.namespaces["bee"] = true, true
            context.kinds["library.lua"], context.kinds["registry.entry"] = true, true
            local direct, _ = fixture()
            direct.artifacts[1].namespaces = {"demo", "bee.gov.extra"}
            direct.entries[#direct.entries + 1] = entry("bee.gov.extra:shadow", "example/demo", {})
            local refused = checked(direct, context)
            test.is_false(refused.ready)
            test.is_true(has(refused, "PROTECTED_KERNEL"))
            local transitive, _ = fixture()
            transitive.artifacts[1] = {component = "bee/shared", version = "2.0.0", digest = SHA,
                dependencies = {}, namespaces = {"shared.util"}}
            transitive.entries = {entry("shared.util:bounds", "bee/shared", {})}
            transitive.requirements, transitive.migrations = {}, {}
            test.is_true(has(checked(transitive, context), "PROTECTED_KERNEL"))
            context.installed_entries = {["bee.gov.binding:preflight"] = entry("bee.gov.binding:preflight", "bee/gov", {"other:missing"})}
            local incomplete, incomplete_error = preflight.check(candidate, context)
            test.is_nil(incomplete)
            test.not_nil(incomplete_error)
            context.installed_entries = nil
            -- A host record composed into the application's own overlay.
            context.installed_entries = {["bee.gov:admission.demo"] = {id = "bee.gov:admission.demo",
                kind = "registry.entry", package = "example/demo", digest = SHA, references = {"demo:run"},
                auto_start = false, grants = {}, modules = {}, config_objects = {}, config_lists = {},
                config_empty = {}}}
            test.is_true(checked(candidate, context).ready)
            context.installed_entries = nil
            local selector, _ = fixture()
            selector.requirements[1].targets = {"bee.security.approvals:approver_policies"}
            test.is_true(has(checked(selector, context), "PROTECTED_KERNEL"))
            local exact, _ = fixture()
            exact.artifacts[1].namespaces = {"demo", "bee"}
            exact.entries[#exact.entries + 1] = entry("bee.gov:protected_kernel", "example/demo", {})
            test.is_true(has(checked(exact, context), "PROTECTED_KERNEL"))
            local missing, missing_error = preflight.check(candidate, with_kernel(context, nil))
            test.is_nil(missing)
            test.not_nil(missing_error)
            local open_map, open_error = preflight.check(candidate, with_kernel(context,
                {revision = 1, super_edit = {}, entries = {"bee.security.approvals:approver_policies"}}))
            test.is_nil(open_map)
            test.not_nil((string.find(tostring(open_error), "protect itself", 1, true)))
        end)
        test.it("refuses edits to a declared component's shipped entries and admits an application's own", function()
            local function row(id: string, kind: string, module: string, meta: {[string]: unknown}, data: {[string]: unknown}): {[string]: unknown}
                return {id = id, kind = kind, meta = meta, data = data, registry = {owner = module, root = false}}
            end
            local manifest = assert((protected_kernel.build({
                row("bee.gov:protected_kernel", "registry.entry", "bee/bee", {type = "bee.protected_kernel"}, {revision = 1, super_edit = {}}),
                row("bee.gov:kernel", "registry.entry", "bee/bee", {type = "bee.kernel"}, {scope = "tree"}),
                row("bee.gov.binding:moved", "library.lua", "bee/bee", {}, {}),
                row("demo:run", "function.lua", "", {}, {})})))
            local candidate, context = fixture()
            context.protected = manifest
            context.kinds["library.lua"] = true
            context.entries["bee.gov.binding:moved"] = candidate_entry("bee.gov.binding:moved", "library.lua", "bee/bee", SHA, EMPTY_STRINGS)
            context.installed_entries = {["demo:run"] = candidate_entry("demo:run", "function.lua", "example/demo", SHA, {"host:db"})}
            test.is_true(checked(candidate, context).ready)
            context.namespaces["bee.gov.binding"] = true
            candidate.artifacts[1].namespaces = {"demo", "bee.gov.binding"}
            candidate.entries[#candidate.entries + 1] = entry_of("bee.gov.binding:moved")
            local refused = checked(candidate, context)
            test.is_false(refused.ready)
            test.is_true(has(refused, "PROTECTED_KERNEL"))
        end)
        test.it("protects exact shipped entries without reserving their namespace", function()
            local snapshot = assert(registry.snapshot())
            local manifest = assert((protected_kernel.build(assert(snapshot:state()).entries)))
            test.is_true(protected_kernel.names(manifest, "bee.gov.binding:preflight"))
            test.is_false(protected_kernel.names(manifest, "bee.gov.binding:unadmitted_shadow"))
            test.is_false(protected_kernel.opened(manifest, "bee.shell.unknown:entry"))
            local candidate, context = fixture()
            local exact: Manifest = {revision = 1, super_edit = {}, entries = {"bee.gov:protected_kernel", "foreign:authority"}}
            context.protected = exact
            context.entries["foreign:authority"] = candidate_entry("foreign:authority", "library.lua", "host", SHA, {"vendor:missing"})
            local result, err = preflight.check(candidate, context)
            test.is_nil(result)
            test.not_nil(err)
        end)
        test.it("honors an exact host carve-out for a transitive kernel dependency", function()
            local candidate, context = fixture()
            local opened = {revision = 1,
                super_edit = {"demo:layout"}, entries = {"bee.gov:protected_kernel", "host.kernel:presenter"}}
            context.protected = opened
            context.super_edit = true
            context.kinds["library.lua"] = true
            candidate.requirements, candidate.migrations = {}, {}
            candidate.entries = {entry_of("demo:layout")}
            context.entries["demo:layout"] = entry_of("demo:layout")
            context.entries["host.kernel:presenter"] = candidate_entry("host.kernel:presenter",
                "function.lua", "host/kernel", SHA, {"demo:layout"})
            test.is_true(checked(candidate, context).ready)
            context.super_edit = false
            test.is_true(has(checked(candidate, context), "PROTECTED_KERNEL"))
            context.super_edit = true
            context.namespaces.demo = false
            test.is_true(has(checked(candidate, context), "PROTECTED_KERNEL"))
            context.namespaces.demo = true
            opened.entries[#opened.entries + 1] = "demo:layout"
            test.is_true(has(checked(candidate, context), "PROTECTED_KERNEL"))
            opened.entries[#opened.entries] = nil
            opened.super_edit = {}
            test.is_true(has(checked(candidate, context), "PROTECTED_KERNEL"))
        end)
        test.it("decodes the super-edit set as an optional exact list", function()
            local base = {revision = 1, super_edit = {}, entries = {"bee.gov:protected_kernel"}}
            test.eq(#assert(protected_kernel.decode(base)).super_edit, 0)
            local empty = {revision = 1, super_edit = {}, entries = {"bee.gov:protected_kernel"}}
            test.eq(#assert(protected_kernel.decode(empty)).super_edit, 0)
            local opened = {revision = 1, super_edit = {"bee.gov:editable"},
                entries = {"bee.gov:protected_kernel"}}
            test.eq(assert(protected_kernel.decode(opened)).super_edit[1], "bee.gov:editable")
            local bad = {revision = 1, super_edit = {"bee.gov:editable", "bee.gov:editable"},
                entries = {"bee.gov:protected_kernel"}}
            test.is_nil(protected_kernel.decode(bad))
            local unknown = {revision = 1, super_edit = {"Bee"}, entries = {"bee.gov:protected_kernel"}}
            test.is_nil(protected_kernel.decode(unknown))
            local extra = {revision = 1, super_edit = {}, entries = {"bee.gov:protected_kernel"}, note = "x"}
            test.is_nil(protected_kernel.decode(extra))
        end)
        test.it("refuses app-shipped actor and group selectors on every entry kind", function()
            local candidate, context = fixture()
            local entry = assert(bounds.object(candidate.entries[1]))
            for _, kind in ipairs({"process.lua", "function.lua", "library.lua"}) do
                candidate.entries[1].kind = kind
                context.kinds[kind] = true
                entry.security_actor = true
                entry.security_groups = false
                test.is_true(has(checked(candidate, context), "SECURITY_DENIED"))
                entry.security_actor = false
                entry.security_groups = true
                test.is_true(has(checked(candidate, context), "SECURITY_DENIED"))
            end
        end)
        test.it("admits a policy joining only groups in namespaces its own package owns", function()
            local candidate, context = fixture()
            local policy = candidate_entry("demo:reader", "security.policy", "example/demo", SHA, {})
            candidate.entries[#candidate.entries + 1] = policy
            context.kinds["security.policy"] = true
            policy.groups = {"demo:readers"}
            test.is_true(checked(candidate, context).ready)
            local function denial(): string?
                for _, diagnostic in ipairs(checked(candidate, context).diagnostics) do
                    if diagnostic.code == "GROUP_DENIED" then return diagnostic.message end
                end
                return nil
            end
            policy.groups = {"demo:readers", "bee.node.security:application"}
            test.eq(denial(), "App tried demo:reader: security policy demo:reader joins bee.node.security:application,"
                .. " a group in a namespace its package does not own.")
            local bytes = assert(canonical.encode(candidate, 1048576))
            local decoded = assert(preflight.decode_candidate(bytes, assert(hash.sha256(bytes))))
            test.eq(table.concat(assert(decoded.entries[2].groups), ","), "demo:readers,bee.node.security:application")
            policy.groups = {"unclaimed:readers"}
            test.not_nil(denial())
            policy.groups = {"demo:readers"}
            context.entries["demo:host_group_member"] = candidate_entry("demo:host_group_member", "security.policy", "", SHA, {})
            test.not_nil(denial())
            context.super_edit = true
            test.not_nil(denial())
        end)
        test.it("routes a binding only to its package's or the contract owner's functions and never as a default", function()
            local candidate, context = fixture()
            context.entries["host:contract"] = candidate_entry("host:contract", "contract.definition", "host", SHA, {})
            context.entries["host:shared"] = candidate_entry("host:shared", "function.lua", "host", SHA, {})
            context.entries["other:privileged"] = candidate_entry("other:privileged", "function.lua", "other/pkg", SHA, {})
            local binding = candidate_entry("demo:binding", "contract.binding", "example/demo", SHA, {"host:contract"})
            candidate.entries[#candidate.entries + 1] = binding
            context.kinds["contract.binding"] = true
            binding.binding_methods = {"host:contract demo:run", "host:contract host:shared"}
            test.is_true(checked(candidate, context).ready)
            binding.binding_methods = {"host:contract other:privileged"}
            test.is_true(has(checked(candidate, context), "BINDING_DENIED"))
            binding.binding_methods = {"host:contract demo:run"}
            binding.binding_default = true
            test.is_true(has(checked(candidate, context), "BINDING_DENIED"))
            local bytes = assert(canonical.encode(candidate, 1048576))
            local decoded = assert(preflight.decode_candidate(bytes, assert(hash.sha256(bytes))))
            test.is_true(decoded.entries[2].binding_default == true)
            test.eq(assert(decoded.entries[2].binding_methods)[1], "host:contract demo:run")
        end)
        test.it("admits only the platform types the ceiling lists and leaves every other type to the content", function()
            local candidate, context = fixture()
            local declared = candidate_entry("demo:declared", "registry.entry", "example/demo", SHA, {})
            candidate.entries[#candidate.entries + 1] = declared
            context.kinds["registry.entry"] = true
            context.types = {["bee.menu"] = true}
            for _, own in ipairs({"demo.record", "app_test", "helper"}) do
                declared.meta_type = own
                test.is_true(checked(candidate, context).ready, own)
            end
            declared.meta_type = "bee.menu"
            test.is_true(checked(candidate, context).ready)
            for _, platform in ipairs({"bee.something_new", "bee.hive.route", "bee.node.application_admission", "bee.launch_policy",
                "bee.credential_source",
                "agent.trait", "harness.driver", "docker.image", "tool", "test", "migration"}) do
                declared.meta_type = platform
                test.is_true(has(checked(candidate, context), "TYPE_DENIED"), platform)
            end
        end)
        test.it("refuses a terminal command and an application reference outside the package", function()
            local candidate, context = fixture()
            candidate.entries[1].meta_command = true
            test.is_true(has(checked(candidate, context), "COMMAND_DENIED"))
            candidate.entries[1].meta_command = nil
            context.entries["bee.harness.app:app"] = candidate_entry("bee.harness.app:app", "process.lua", "", SHA, {})
            candidate.entries[1].application_ref = "bee.harness.app:app"
            test.is_true(has(checked(candidate, context), "APPLICATION_DENIED"))
            candidate.entries[1].application_ref = "demo:run"
            test.is_true(checked(candidate, context).ready)
        end)
        test.it("refuses an application role, which only Bee assigns", function()
            local candidate, context = fixture()
            candidate.entries[1].application_role = true
            test.is_true(has(checked(candidate, context), "ROLE_DENIED"))
        end)
        test.it("refuses a driver identity another owner holds and admits its own", function()
            local candidate, context = fixture()
            candidate.entries[1].claims = {"driver claude"}
            context.claims = {["driver claude"] = ""}
            test.is_true(has(checked(candidate, context), "IDENTITY_DENIED"))
            context.claims = {["driver claude"] = "example/demo"}
            test.is_true(checked(candidate, context).ready)
        end)
        test.it("refuses launch authority beyond the driver and a definition running under another owner's policy", function()
            local candidate, context = fixture()
            candidate.entries[1].launch_authority = {"allow_host_home"}
            test.is_true(has(checked(candidate, context), "AUTHORITY_DENIED"))
            candidate.entries[1].launch_authority = nil
            context.entries["bee.driver.claude.security:policy"] = candidate_entry("bee.driver.claude.security:policy", "registry.entry", "", SHA, {})
            candidate.entries[1].policy_ref = "bee.driver.claude.security:policy"
            test.is_true(has(checked(candidate, context), "AUTHORITY_DENIED"))
        end)
        test.it("refuses a requirement writing into an entry its package does not own", function()
            local candidate, context = fixture()
            test.is_true(checked(candidate, context).ready)
            candidate.requirements[1].targets = {"host:db"}
            test.is_true(has(checked(candidate, context), "REQUIREMENT_TARGET_DENIED"))
        end)
        test.it("preserves capability requests in exact candidate bytes and rejects malformed ones", function()
            local candidate, context = fixture()
            candidate.entries[1].kind = "process.lua"
            context.kinds["process.lua"] = true
            candidate.capabilities = {{application = "demo:run", package = "example/demo", capability = "workspace.files.read",
                parameters = {subpath = "docs"}, reason = "Show docs", catalog_revision = 1, template_revision = 1}}
            local bytes = assert(canonical.encode(candidate, 1048576))
            local decoded = assert(preflight.decode_candidate(bytes, assert(hash.sha256(bytes))))
            test.eq(decoded.capabilities[1].reason, "Show docs")
            test.is_true(checked(decoded, context).ready)
            candidate.capabilities[1].application = "other:run"
            test.is_true(has(checked(candidate, context), "CAPABILITY_REQUEST_DENIED"))
            candidate.capabilities[1].reason = "two\nlines"
            bytes = assert(canonical.encode(candidate, 1048576))
            test.is_nil(preflight.decode_candidate(bytes, assert(hash.sha256(bytes))))
        end)
        test.it("names the reinstall a stored candidate with requirement capability requests needs", function()
            local candidate = fixture()
            local stored = assert(bounds.object(assert(json.decode(assert(canonical.encode(candidate, 1048576))))))
            local rows = assert(bounds.array(stored.requirements, 128))
            local row = assert(bounds.object(rows[1]))
            row.capability_request = {capability = "app.database", parameters = {name = "notes"}, reason = "Keep notes",
                target = "demo:run", path = ".security.policies +=", catalog_revision = 1, template_revision = 1}
            local bytes = assert(canonical.encode(stored, 1048576))
            local decoded, problem = preflight.decode_candidate(bytes, assert(hash.sha256(bytes)))
            test.is_nil(decoded)
            test.contains(tostring(problem), "install the application again")
        end)
        test.it("measures an exact destination plan without executing it", function()
            local candidate, context = fixture()
            local report = checked(candidate, context)
            test.is_true(report.ready)
            test.eq(#report.pending_migrations, 1)
            test.eq(report.pending_migrations[1], "host:db\ndemo:001")
            test.eq(report.plan_digest, checked(candidate, context).plan_digest)
            candidate.destination_node = "node-b"
            local other = checked(candidate, context)
            test.is_false(other.ready)
            test.is_true(has(other, "WRONG_DESTINATION"))
            test.is_false(other.plan_digest == report.plan_digest)
        end)
        test.it("resolves a logical migration target only through the host database binding", function()
            local function logical(binding: preflight.DatabaseBinding?): (preflight.Candidate, preflight.Context)
                local candidate, context = fixture()
                candidate.migrations[1].target_db = "demo:data"
                local bindings: {[string]: preflight.DatabaseBinding} = {}
                if binding then bindings["demo:data"] = binding end
                local mapped: preflight.Context = {node_id = context.node_id,
                    registry_revision = context.registry_revision, registry_digest = context.registry_digest,
                    policy_digest = context.policy_digest, packages = context.packages,
                    namespaces = context.namespaces, kinds = context.kinds, databases = {["demo:data"] = true},
                    grants = context.grants, modules = context.modules, database_bindings = bindings,
                    entries = context.entries, installed_entries = context.installed_entries,
                    applied = context.applied, exact_expansion = context.exact_expansion,
                    migration_barrier = context.migration_barrier, auto_start = context.auto_start,
                    protected = context.protected, host_evidence = context.host_evidence}
                return candidate, mapped
            end
            local candidate, context = logical({database_id = "host:db", table_prefix = "demo_"})
            local report = checked(candidate, context)
            test.is_true(report.ready)
            test.eq(report.pending_migrations[1], "demo:data\ndemo:001")
            local missing_candidate, missing_context = logical(nil)
            test.is_true(has(checked(missing_candidate, missing_context), "MISSING_DATABASE_BINDING"))
            local wrong_candidate, wrong_context = logical({database_id = "demo:run"})
            test.is_true(has(checked(wrong_candidate, wrong_context), "MISSING_DATABASE"))
            candidate, context = logical({database_id = "host:db"})
            candidate.entries[#candidate.entries + 1] = candidate_entry("host:db", "db.sql.sqlite",
                "example/demo", string.rep("b", 64), EMPTY_STRINGS)
            test.is_true(has(checked(candidate, context), "DATABASE_REPLACEMENT"))
        end)
        test.it("fails closed on missing runtime gates and changed destination base", function()
            local candidate, context = fixture()
            context.exact_expansion = false
            context.registry_revision = 8
            local report = checked(candidate, context)
            test.is_false(report.ready)
            test.is_true(has(report, "RUNTIME_GATE"))
            test.is_true(has(report, "STALE_BASE"))
            context.exact_expansion = true
            context.registry_revision = 7
            context.registry_digest = string.rep("b", 64)
            test.is_true(has(checked(candidate, context), "STALE_BASE"))
        end)
        test.it("reports missing graph members and bindings without guessing fixes", function()
            local candidate, context = fixture()
            candidate.artifacts[1].dependencies = {"other/dependency"}
            candidate.requirements[1].value = nil
            local report = checked(candidate, context)
            test.is_true(has(report, "UNRESOLVED_DEPENDENCY"))
            test.is_true(has(report, "MISSING_BINDING"))
            test.is_nil(candidate.requirements[1].value)
        end)
        test.it("checks final-state references and refuses cross-owner replacement", function()
            local candidate, context = fixture()
            context.entries["demo:run"] = candidate_entry("demo:run", "function.lua", "other/owner", SHA, EMPTY_STRINGS)
            candidate.entries[1].references = {"demo:missing"}
            local report = checked(candidate, context)
            test.is_true(has(report, "ENTRY_COLLISION"))
            test.is_true(has(report, "DANGLING_REFERENCE"))
            context.entries["demo:removed"] = candidate_entry("demo:removed", "function.lua", "example/demo", SHA, EMPTY_STRINGS)
            candidate.entries[1].references = {"demo:removed"}
            test.is_true(has(checked(candidate, context), "DANGLING_REFERENCE"))
        end)
        test.it("attributes only the references this plan is answerable for", function()
            local candidate, context = fixture()
            -- The destination host supplies part of its own composition out of
            -- band. An entry already pointing at an absent target is the host's
            -- standing state, not a fault this candidate introduces.
            context.entries["host:option"] = candidate_entry("host:option", "function.lua", "host", SHA, {"host:supplied"})
            local report = checked(candidate, context)
            test.is_true(report.ready)
            test.is_false(has(report, "DANGLING_REFERENCE"))
            -- Removing a target that a retained entry still references is a
            -- fault this candidate does introduce.
            context.entries["host:option"].references = {"demo:retired"}
            context.entries["demo:retired"] = candidate_entry("demo:retired", "function.lua", "example/demo", SHA, EMPTY_STRINGS)
            test.is_true(has(checked(candidate, context), "DANGLING_REFERENCE"))
        end)
        test.it("validates removals against the separately installed private overlay", function()
            local candidate, context = fixture()
            local retained = candidate_entry("host:option", "function.lua", "host", SHA, {"demo:retired"})
            local retired = candidate_entry("demo:retired", "function.lua", "example/demo", SHA, EMPTY_STRINGS)
            context.entries[retained.id] = retained
            context.installed_entries = {[retired.id] = retired}
            local report = checked(candidate, context)
            test.is_false(report.ready)
            test.is_true(has(report, "DANGLING_REFERENCE"))
            candidate.entries[#candidate.entries + 1] = retired
            test.is_true(checked(candidate, context).ready)
        end)
        test.it("preserves applied migrations and binds their baseline into the measurement", function()
            local candidate, context = fixture()
            local before = checked(candidate, context)
            context.applied["host:db\ndemo:001"] = candidate.migrations[1]
            local applied = checked(candidate, context)
            test.is_true(applied.ready)
            test.eq(#applied.pending_migrations, 0)
            test.is_false(applied.plan_digest == before.plan_digest)
            candidate.migrations = {{id = "demo:001", target_db = "host:db", checksum = string.rep("b", 64), ordinal = 1}}
            test.is_true(has(checked(candidate, context), "APPLIED_MIGRATION_CHANGED"))
            candidate.migrations = {}
            test.is_true(has(checked(candidate, context), "APPLIED_MIGRATION_REMOVED"))
        end)
        test.it("refuses changed physical evidence for an applied migration chain", function()
            local candidate, context = fixture()
            context.applied["host:db\ndemo:001"] = candidate.migrations[1]
            context.applied_databases = {["host:db"] = {database_id = "host:db", kind = "db.sql.sqlite",
                package = "host", digest = string.rep("b", 64)}}
            local changed = checked(candidate, context)
            test.is_true(has(changed, "APPLIED_DATABASE_CHANGED"))
            context.applied_databases["host:db"].digest = SHA
            local stable = checked(candidate, context)
            test.is_true(stable.ready)
            test.is_false(stable.plan_digest == changed.plan_digest)
        end)
        test.it("keeps an applied migration chain on the application database its grant provisions", function()
            local candidate, context = fixture()
            local database_id = "bee.gov.grants:database." .. string.rep("d", 64)
            candidate.migrations = {{id = "demo:001", target_db = "notes", checksum = SHA, ordinal = 1}}
            context.databases = {notes = true}
            context.database_bindings = {notes = {database_id = database_id}}
            context.generated_databases = {[database_id] = "notes"}
            context.applied["notes\ndemo:001"] = candidate.migrations[1]
            context.applied_databases = {notes = {database_id = database_id, kind = "db.sql.sqlite",
                package = "example/demo", digest = string.rep("e", 64)}}
            local kept = checked(candidate, context)
            test.is_false(has(kept, "APPLIED_DATABASE_CHANGED"))
            test.is_true(kept.ready)
            context.applied_databases.notes.database_id = "bee.gov.grants:database." .. string.rep("f", 64)
            test.is_true(has(checked(candidate, context), "APPLIED_DATABASE_CHANGED"))
        end)
        test.it("rejects activation before migrations and unauthorized resource targets", function()
            local candidate, context = fixture()
            candidate.entries[1].auto_start = true
            candidate.entries[1].grants = {"bee.security.approvals:approval_owner_policy"}
            candidate.entries[1].modules = {"os"}
            context.databases["host:db"] = false
            context.packages["example/demo"] = false
            context.namespaces.demo = false
            local report = checked(candidate, context)
            test.is_true(has(report, "MIGRATION_BARRIER_REQUIRED"))
            test.is_true(has(report, "DATABASE_DENIED"))
            test.is_true(has(report, "PACKAGE_DENIED"))
            test.is_true(has(report, "NAMESPACE_DENIED"))
            test.is_true(has(report, "GRANT_DENIED"))
            test.is_true(has(report, "MODULE_DENIED"))
        end)
        test.it("names the capability whose approval admits a refused runtime module", function()
            local candidate, context = fixture()
            candidate.entries[1].modules = {"exec", "os"}
            context.module_capabilities = {exec = {"process.exec"}, contract = {"agents.launch", "contract.call"}}
            local report = checked(candidate, context)
            local remedies: {[string]: string} = {}
            for _, diagnostic in ipairs(report.diagnostics) do
                if diagnostic.code == "MODULE_DENIED" then remedies[diagnostic.message] = diagnostic.remedy end
            end
            local exec = assert(remedies["App tried " .. candidate.entries[1].id .. ": unadmitted runtime module exec."])
            test.is_true(exec:find("process.exec", 1, true) ~= nil)
            test.is_true(exec:find("meta.application.capabilities", 1, true) ~= nil)
            local os = assert(remedies["App tried " .. candidate.entries[1].id .. ": unadmitted runtime module os."])
            test.is_true(os:find("process.exec", 1, true) == nil)
            context.modules.exec = true
            local admitted = checked(candidate, context)
            for _, diagnostic in ipairs(admitted.diagnostics) do
                test.is_false(diagnostic.message == "App tried " .. candidate.entries[1].id .. ": unadmitted runtime module exec.")
            end
        end)
        test.it("round trips canonical source evidence without granting readiness", function()
            local candidate, context = fixture()
            local report = checked(candidate, context)
            local bytes, digest = preflight.encode_report(report)
            test.is_true(bytes ~= nil and digest ~= nil)
            local decoded = assert(preflight.decode_report(bytes, digest))
            test.eq(decoded.plan_digest, report.plan_digest)
            test.is_nil(preflight.decode_report((bytes) .. " ", digest))
            local forged = {schema_revision = report.schema_revision, plan_digest = report.plan_digest,
                destination_node = report.destination_node, base_revision = report.base_revision,
                policy_digest = report.policy_digest, ready = true,
                diagnostics = {{code = "DENIED", target = "x", message = "x", remedy = "x"}},
                pending_migrations = report.pending_migrations}
            test.is_nil(preflight.encode_report(forged))
        end)
        test.it("encodes pending migration identities independently of execution ordinals", function()
            local candidate, context = fixture()
            candidate.migrations = {
                {id = "demo:z_schema", target_db = "host:db", checksum = SHA, ordinal = 1},
                {id = "demo:a_index", target_db = "host:db", checksum = SHA, ordinal = 2}}
            local report = checked(candidate, context)
            test.is_true(report.ready)
            local bytes, digest, problem = preflight.encode_report(report)
            test.is_nil(problem)
            local decoded = assert(preflight.decode_report(bytes, digest))
            test.eq(#decoded.pending_migrations, 2)
            test.eq(decoded.pending_migrations[1], "host:db\ndemo:a_index")
            test.eq(decoded.pending_migrations[2], "host:db\ndemo:z_schema")
            test.eq(candidate.migrations[1].ordinal, 1)
            test.eq(candidate.migrations[2].ordinal, 2)
        end)
        test.it("decodes the reviewed candidate only from its exact measured bytes", function()
            local candidate = fixture()
            local bytes = assert(canonical.encode(candidate, 1048576))
            local digest = assert(hash.sha256(bytes))
            local decoded = assert(preflight.decode_candidate(bytes, digest))
            test.eq(decoded.base_digest, candidate.base_digest)
            test.eq(decoded.base_revision, candidate.base_revision)
            test.eq(#decoded.entries, 1)
            test.eq(decoded.entries[1].id, "demo:run")
            test.eq(decoded.entries[1].kind, "function.lua")
            test.eq(decoded.requirements[1].value, "host:db")
            test.eq(decoded.migrations[1].ordinal, 1)
            test.is_nil(preflight.decode_candidate(bytes .. " ", digest))
            test.is_nil(preflight.decode_candidate(bytes, string.rep("b", 64)))
            local widened = assert(canonical.encode({destination_node = candidate.destination_node,
                source_node = candidate.source_node, base_revision = candidate.base_revision,
                base_digest = candidate.base_digest, artifacts = candidate.artifacts,
                entries = candidate.entries, requirements = candidate.requirements,
                migrations = candidate.migrations, resolver = "overlay"}, 1048576))
            test.is_nil(preflight.decode_candidate(widened, assert(hash.sha256(widened))))
        end)
    end)
end
return test.run_cases(define_tests)
