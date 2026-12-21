-- MIT. The MCP tool protocol as JSON-RPC 2.0 over one HTTP request, pure:
-- requests are decoded strictly, replies are built as the protocol shapes
-- them, with the built-in tool descriptions. Configured component tools join
-- these at admission. Nothing here executes a tool or reads a store.
local bounds = require("bounds")
local workspace_protocol = require("workspace_protocol")
local docs_protocol = require("docs_protocol")
local delivery_protocol = require("delivery_protocol")
local session_tools = require("session_tools")
local json_schema = require("json_schema")
local canonical = require("canonical")
local tool_folds = require("tool_folds")
local M = {}
local part_arguments = require("part_arguments")
type Object = part_arguments.Object
function M.is_retired_tool(name: string): boolean
    return tool_folds.fold(name) ~= nil or name == "thread_launch" or name == "run_status" or name == "run_wait" or name == "run_cancel"
        or name == "session_directory" or name == "session_inbox" or name == "session_ack" or name == "session_reply"
        or name == "thread_sessions" or name == "launch_definitions" or name == "thread_wait" or name == "thread_notify"
end
M.PROTOCOL = "2025-06-18"
M.SERVER = {name = "bee", version = "1"}
M.MAX_BODY_BYTES = 524288
type RpcId = string | number
type RequestCall = {id: RpcId, method: string, params: Object, notification: false}
type NotificationCall = {method: string, params: Object, notification: true}
type Call = RequestCall | NotificationCall
type Tool = session_tools.Tool
type ListedTool = {name: string, description: string, inputSchema: Object, outputSchema: Object, annotations: Object}
type ToolList = {tools: {ListedTool}}
local READ_ANNOTATIONS: Object = {readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false}
local WRITE_ANNOTATIONS: Object = {readOnlyHint = false, destructiveHint = false, idempotentHint = true, openWorldHint = false}
-- The component owns these links; the host fills each one through a typed
-- requirement. A built-in description never hard-codes a host policy ID.
type ToolPolicyRefs = {question: string, session: string, read: string, message: string, overlay: string, docs: string, components: string, delivery: string, publish: string, application_open: string, tests: string, app_tools: string, capabilities: string, capability: string, install: string, hub_publish: string, workspace: string}
local TOOL_POLICY_REFS: ToolPolicyRefs = {
    question = "bee.gateway.env:tool_question_policy_ref",
    session = "bee.gateway.env:tool_session_policy_ref",
    read = "bee.gateway.env:tool_read_policy_ref",
    message = "bee.gateway.env:tool_message_policy_ref",
    overlay = "bee.gateway.env:tool_overlay_policy_ref",
    docs = "bee.gateway.env:tool_docs_policy_ref",
    components = "bee.gateway.env:tool_components_policy_ref",
    delivery = "bee.gateway.env:tool_delivery_policy_ref",
    publish = "bee.gateway.env:tool_publish_policy_ref",
    application_open = "bee.gateway.env:tool_application_open_policy_ref",
    app_tools = "bee.gateway.env:tool_app_tools_policy_ref",
    tests = "bee.gateway.env:tool_tests_policy_ref",
    capabilities = "bee.gateway.env:tool_read_policy_ref",
    capability = "bee.gateway.env:tool_read_policy_ref",
    install = "bee.gateway.env:tool_install_policy_ref",
    hub_publish = "bee.gateway.env:tool_hub_publish_policy_ref",
    workspace = "bee.gateway.env:tool_workspace_policy_ref",
}
local BUILTIN_POLICY_REFS: {[string]: boolean} = {}
for _, reference in pairs(TOOL_POLICY_REFS) do BUILTIN_POLICY_REFS[reference] = true end
M.TOOL_POLICY_REFS = TOOL_POLICY_REFS
function M.is_tool_policy_reference(value: string): boolean return BUILTIN_POLICY_REFS[value] == true end
-- operation_schema: the input schema of a tool that takes one operation and
-- the fields that operation names; every other field is refused.
local function operation_schema(tool: string, properties: Object, required: {[string]: {string}}, examples: {Object}?): Object
    local fields = part_arguments.OPERATION_FIELDS[tool] or {}
    local operations = tool_folds.OPERATIONS[tool] or {}
    local clauses: {Object} = {}
    for _, operation in ipairs(operations) do
        local needed = required[operation]
        if needed and #needed > 0 then
            clauses[#clauses + 1] = {["if"] = {properties = {operation = {const = operation}}}, ["then"] = {required = needed}}
        end
    end
    local names: {string} = {}
    for name in pairs(properties) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
        local owners: {string} = {}
        for _, operation in ipairs(operations) do
            if bounds.member(name, fields[operation] or {}) then owners[#owners + 1] = operation end
        end
        if #owners < #operations then
            clauses[#clauses + 1] = {["if"] = {properties = {operation = {enum = owners}}}, ["else"] = {["not"] = {required = {name}}}}
        end
    end
    local all: Object = {operation = {type = "string", enum = operations}}
    for name, schema in pairs(properties) do all[name] = schema end
    local schema: Object = {type = "object", additionalProperties = false, required = {"operation"}, properties = all, allOf = clauses}
    if examples then schema.examples = examples end
    return schema
end
local TOOLS: {Tool} = {
    {name = "profile", title = "Read and save agent profiles", description = "Read, propose and write saved agent profiles in the bound workspace by operation. get {profile_id} returns one profile; list {after_key?, expected_cursor?, limit?, definition_ref?, query?, sort?} lists profiles with the names the person gave them, query matching a name; propose {profile_id, expected_revision: 0, idempotency_key, profile} asks the person in Needs you to review and approve a specific new saved profile (provider/model, role, context, folder access, privileges) before save; status {approval_id} reads that proposal's decision state; put {profile_id, expected_revision, idempotency_key, profile, approval_id?} saves a delegated profile within its approving grant or saves the exact approved new profile when approval_id is supplied, refusing names already held in the workspace. Writes use compare-and-swap revisions and never auto-approve gated traits.",
        operation = "bee.harness.binding:profile_tool",
        policies = {TOOL_POLICY_REFS.session}, annotations = WRITE_ANNOTATIONS,
        schema = operation_schema("profile", {profile_id = {type = "string", minLength = 1, maxLength = 160},
            after_key = {type = "string"}, expected_cursor = {type = "integer", minimum = 0}, limit = {type = "integer", minimum = 1, maximum = 64},
            definition_ref = {type = "string"}, query = {type = "string", maxLength = 80}, sort = {enum = {"name", "driver"}},
            expected_revision = {type = "integer", minimum = 0}, idempotency_key = {type = "string", minLength = 1, maxLength = 160},
            approval_id = {type = "string", minLength = 1, maxLength = 160},
            profile = session_tools.profile_schema()},
            {get = {"profile_id"}, put = {"profile_id", "expected_revision", "idempotency_key", "profile"},
                propose = {"profile_id", "expected_revision", "idempotency_key", "profile"}, status = {"approval_id"}},
            {{operation = "list", query = "review"}, {operation = "get", profile_id = "0198f1c2-0000-7000-8000-000000000000"}})},
    {name = "question", title = "Question", description = "Ask the person a typed question in Needs you. Ask with an idempotency_key, prompt and response_schema (JSON Schema). Read the approval_id until terminal: decided responses contain the validated answer; expired, withdrawn or denied finishes without an answer. Withdraw an abandoned question with its observed revision and digests.", operation = "bee.approvals.binding:request",
        policies = {TOOL_POLICY_REFS.question}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"operation"}, properties = {
            operation = {type = "string", enum = {"ask", "read", "withdraw"}}, idempotency_key = {type = "string", minLength = 1, maxLength = 160},
            prompt = {type = "string", minLength = 1, maxLength = 4096}, response_schema = {type = "object"}, ttl_ms = {type = "integer", minimum = 1, maximum = 600000},
            approval_id = {type = "string"}, expected_revision = {type = "integer", minimum = 1}, proposal_digest = {type = "string"}, reviewed_digest = {type = "string"}}}},
    {name = "thread_read", title = "Read conversation history", description = "Read committed records of the bound thread after a cursor, or of a member_thread the caller belongs to, such as the thread of a session it opened. A member_thread is refused unless the caller is an active member; the thread owner checks it again.", operation = "bee.threads.binding:read_after",
        policies = {TOOL_POLICY_REFS.read},
        schema = {type = "object", additionalProperties = false, properties = {cursor = {type = "integer", minimum = 0}, limit = {type = "integer", minimum = 1, maximum = 64},
            member_thread = {type = "string", minLength = 1, maxLength = 160, description = "A thread the caller is a member of, such as the thread of a session it opened; omit for the bound thread"}}}, annotations = READ_ANNOTATIONS},
    {name = "thread_message", title = "Add conversation notes", description = "Record one note on the bound thread transcript as the authenticated subject. Recorded only; does not schedule execution. To give a session work call session_send.", operation = "bee.threads.binding:record",
        policies = {TOOL_POLICY_REFS.message}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"idempotency_key", "message_id", "message_kind", "content"}, properties = {
            idempotency_key = {type = "string", minLength = 1, maxLength = 160}, message_id = {type = "string", minLength = 1, maxLength = 160},
            message_kind = {type = "string", enum = {"progress", "notification"}},
            content = {type = "object", additionalProperties = false, properties = {text = {type = "string", maxLength = 16384}, artifact_ref = {type = "string", minLength = 1, maxLength = 160}}},
        }}},
    {name = "capabilities", title = "Read available permissions", description = "Read-only report of what this workspace's host admits for this agent: the admitted tool set with the policy each tool runs under, the trait catalog with allowed, active and requestable traits, the bound workspace and thread, and the guide and preflight tools for authoring. Read it before authoring; it names no secret and grants nothing.",
        operation = "bee.gateway.binding:surface",
        policies = {TOOL_POLICY_REFS.capabilities},
        schema = {type = "object", additionalProperties = false, properties = table.create(0, 1),
            examples = {{}}}, annotations = READ_ANNOTATIONS},
    {name = "overlay", title = "Overlay", description = "Read-only guide index, sections and worked example (guide names no overlay_id; without section it returns the short index, with section one section, with include_example the entries JSON), or create, list files in, read, put, append, remove or freeze a caller-owned overlay. List files in overlay requires overlay_id; without one list returns your own overlay IDs. For files over 65,536 bytes, put the first chunk then append bounded chunks with the exact byte offset. The owner returns the file's SHA-256 digest; put and append take result_digest as an optional assertion of the resulting file's digest. Reads change nothing; creates, puts, appends, removes and freezes change the overlay.",
        operation = "bee.gov.traits:overlay_call",
        policies = {TOOL_POLICY_REFS.overlay}, annotations = WRITE_ANNOTATIONS,
        schema = workspace_protocol.overlay_schema(part_arguments.MAX_WORKSPACE_TEXT_BYTES, part_arguments.MAX_WORKSPACE_BASE64_BYTES)},
    {name = "docs", title = "Docs", description = "Read the platform documentation that ships inside Bee, offline: list the corpus by topic (at most 64 per page), search it for a phrase (at most 16 matches per page), or read one bounded window of one document by stable id (at most 16,384 bytes per window, honoring offset after section selection). For anything the bundled corpus does not cover, web_search, web_read, web_toc and web_index read the live documentation site the corpus is selected from (search results, one page by path, the table of contents, the curated llms.txt index), each as one window with next_offset. Use it to look up how the runtime modules an application author calls work (process, channel, tty, registry, sql, fs, http, events), Bee's own contracts (application, threads, hive and cross-node subscriptions, placement, gateway, storage, UI) and the terminal toolkit for drawing, layout, styles and input.", operation = "bee.docs.traits:call",
        policies = {TOOL_POLICY_REFS.docs}, annotations = READ_ANNOTATIONS,
        schema = docs_protocol.schema()},
    {name = "components", title = "Components", consent = true, description = "Read-only inspection of installed registry components, Hub packages and resolved installation plans. catalog {query?, page?, keyword?} discovers Hub packages; details {component} describes one; inspect {component, version} reads one exact Hub artifact (an exact version is required) as entry summaries first, at most 32 per page with next_offset, then page entries or read selected source windows; state {component, version} reads its metadata, resources and entry summaries the same way; files {component, version, resource, path?, offset?, limit?} pages a packaged directory; read_file {component, version, resource, path, offset?, limit?} reads one packaged file window of at most 16,384 bytes with next_offset; installed takes no request body and reads effective component inventory plus applications, the apps your workspace can open with application_open as {id, title, singleton}; installed_source {component, version, entry_id?, expected_revision?, offset?, limit?} lists and pages Lua source of an exact installed component, including local dev versions, under its registry revision; plan resolves dependencies and capabilities without applying. Hub artifact inspection and installed inspection are different sources and may differ. This tool cannot apply or write the registry; hub_install asks the person to install a package.", operation = "bee.hub.traits:call",
        policies = {TOOL_POLICY_REFS.components}, annotations = READ_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"operation"}, properties = {
            operation = {type = "string", enum = {"catalog", "details", "inspect", "state", "files", "read_file", "installed", "installed_source", "plan"}},
            request = {type = "object", additionalProperties = false,
                properties = {
                    query = {type = "string", maxLength = 160},
                    page = {type = "integer", minimum = 1},
                    keyword = {type = "string", maxLength = 160},
                    component = {type = "string", minLength = 1, maxLength = 160},
                    version = {type = "string", minLength = 1, maxLength = 128},
                    resource = {type = "string", minLength = 1, maxLength = 160},
                    path = {type = "string", minLength = 1, maxLength = 1024},
                    offset = {type = "integer", minimum = 0},
                    limit = {type = "integer", minimum = 1, maximum = 16384,
                        description = "read_file windows accept at most 16384 bytes"},
                    entry_id = {type = "string", minLength = 1, maxLength = 160},
                    expected_revision = {type = "integer", minimum = 0},
                    expected_digest = {type = "string", pattern = "^[0-9a-f]{64}$"},
                    parameters = {type = "array", maxItems = 32},
                    entry_offset = {type = "integer", minimum = 0,
                        description = "inspect/state entry page cursor; omit for the first page"},
                    entry_limit = {type = "integer", minimum = 1, maximum = 32,
                        description = "inspect/state entries per page, at most 32"},
                    include_data = {type = "boolean",
                        description = "inspect/state only: include entry source in the paged window; summaries travel otherwise"},
                },
                description = "Per-operation fields the Hub facade enforces: catalog takes query/page/keyword; "
                    .. "details takes component; inspect and state take component and an exact version, with "
                    .. "entry_offset, entry_limit and include_data paging entry summaries; files and "
                    .. "read_file take component, version, resource and path; installed takes nothing; "
                    .. "installed_source takes component and version, then entry_id with expected_revision to page; "
                    .. "plan takes its resolution request. Unknown fields are refused."},
        },
        examples = {
            {operation = "catalog", request = {query = "counter", page = 1}},
            {operation = "installed"},
            {operation = "installed_source", request = {component = "bee/application", version = "0.1.0-dev"}},
            {operation = "read_file", request = {component = "acme/tool", version = "1.2.3",
                resource = "package", path = "init.lua", offset = 0, limit = 16384}},
        }}},
    {name = "hub_install", title = "Request app installation and removal", consent = true, description = "Ask the person to install, update or remove one Hub package in this agent's workspace, or poll that request. install {component, version?, parameters?}: the host resolves the exact plan (the newest release when version is omitted, an update when the package is already installed through the Hub) and files one approval showing the package, version, source, dependency changes, the security policies it adds, replaces or removes, migrations and auto-start entries; optional parameters fill declared requirements with typed values and the same validation as Library Configure; application packages use the Library governed delivery and one installation approval. uninstall {component} removes one package this installer holds with the dependencies only it uses: the approval shows the removed packages and policies, governed applications retain saved data and applied library migrations block removal. Filing changes nothing and a retry for the same plan replays the same request. status {request_id} reports pending, refused (the person denied it or it expired), approved (applying), applied, or failed with the Hub code and message; the owner worker applies exactly the approved plan.",
        operation = "bee.gateway.binding:hub_install",
        policies = {TOOL_POLICY_REFS.install}, annotations = WRITE_ANNOTATIONS,
        schema = operation_schema("hub_install", {
            component = {type = "string", minLength = 3, maxLength = 160, description = "install and uninstall: Hub package as owner/name"},
            version = {type = "string", minLength = 1, maxLength = 128, description = "install: exact version; omit for the newest release"},
            parameters = {type = "array", maxItems = 128, description = "install: declared configuration values; package schema validates each typed value",
                items = {type = "object", additionalProperties = false, required = {"name", "value"}, properties = {
                    name = {type = "string", minLength = 1, maxLength = 256}, value = {}}}},
            request_id = {type = "string", minLength = 1, maxLength = 160, description = "status: the request_id install or uninstall returned"},
        }, {install = {"component"}, uninstall = {"component"}, status = {"request_id"}},
            {{operation = "install", component = "acme/tool"}, {operation = "status", request_id = "0198f1c2-0000-7000-8000-000000000000"}})},
    {name = "hub_publish", title = "Request package publication", description = "Ask the person to publish one package to the Wippy Hub from this agent's workspace, or poll that request. publish {component, version, visibility, source}: the worker seals the source tree into one .wapp file without uploading and files one approval showing the module, version, pack digest, visibility, organization and source tree; filing changes nothing on the Hub. status {request_id} reports pending, refused (the person denied it or it expired), approved (the owner worker is uploading), applied, or failed with the Hub code and message; after approval the owner worker uploads the sealed pack without any poll. The publishing credential never reaches the agent; only the host uploader uses it after approval.",
        operation = "bee.gateway.binding:hub_publish",
        policies = {TOOL_POLICY_REFS.hub_publish}, annotations = WRITE_ANNOTATIONS,
        schema = operation_schema("hub_publish", {
            component = {type = "string", minLength = 3, maxLength = 160, description = "publish: Hub package as owner/name under the host publishing organization"},
            version = {type = "string", minLength = 1, maxLength = 128, description = "publish: exact version to publish"},
            visibility = {type = "string", enum = {"public", "private"}, description = "publish: module visibility for a newly created module"},
            source = {type = "string", minLength = 1, maxLength = 8192, description = "publish: absolute locked source tree the host admits"},
            request_id = {type = "string", minLength = 1, maxLength = 160, description = "status: the request_id publish returned"},
        }, {publish = {"component", "version", "visibility", "source"}, status = {"request_id"}})},
    {name = "delivery", title = "Deliver application changes", description = "Check a frozen component pack without staging it (preflight needs the frozen snapshot_digest, runs the destination checks for modules, capabilities, protected definitions and host policies, and stages nothing; call it before request), request delivery of your frozen pack to this destination (request publishes the frozen artifact, stages it and reads the destination's preflight verdict and needs snapshot_digest), or read a staged version's review, selection and activation status (status needs neither digest nor node; source_node and intent_id narrow it). It names the human steps it cannot take: the person approves the installation in Needs you, with the permissions it adds and every database migration it runs, and Bee installs it at once; the application then opens from Start, Apps, and Library shows installed versions and their history. Preflight checks without staging; request stages and prepares installation for person approval; status only reads.",
        operation = "bee.gov.traits:delivery_call",
        policies = {TOOL_POLICY_REFS.delivery}, annotations = WRITE_ANNOTATIONS,
        schema = delivery_protocol.schema()},
    {name = "publish", title = "Publish", consent = true, description = "Publish the exact application version a person has already reviewed, selected, approved and had applied at this destination. Use delivery request first and wait for the person; publication refuses any version that is not locally reviewed and applied.", operation = "bee.gov.traits:publish_call",
        policies = {TOOL_POLICY_REFS.publish}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"source_overlay_id", "version"}, properties = {
            workspace_id = {type = "string", minLength = 1, maxLength = 160, description = "This session's own workspace, the default; any other is refused"},
            source_overlay_id = {type = "string", minLength = 1, maxLength = 160},
            version = {type = "string", minLength = 1, maxLength = 160},
        }}},
    {name = "elevation", title = "Request permissions and read their decisions", description = "Ask the person to elevate this attempt with one host catalog capability for a bounded time, or poll that request. request {capability, parameters?, ttl_ms?} files one approval showing the catalog's own wording bound to this thread and attempt; filing grants nothing and a retry replays the same approval. status {approval_id} reports the pending decision until the person decides; on approval it consumes the decision exactly once and writes the thread-actor grant the attempt resolves, returning its grant, and a replayed poll replays the same grant. Pass a granted approval_id to process_run or http_request.",
        operation = "bee.gateway.binding:elevation",
        policies = {TOOL_POLICY_REFS.capability}, annotations = WRITE_ANNOTATIONS,
        schema = operation_schema("elevation", {
            capability = {type = "string", minLength = 1, maxLength = 160, description = "request: the host catalog capability"},
            parameters = {type = "object", description = "request: the capability's parameters"},
            ttl_ms = {type = "integer", minimum = 1, maximum = 86400000, description = "request: how long the grant lasts"},
            approval_id = {type = "string", minLength = 1, maxLength = 160, description = "status: the approval_id request returned"},
        }, {request = {"capability"}, status = {"approval_id"}},
            {{operation = "request", capability = "process.exec", parameters = {command = "go"}}, {operation = "status", approval_id = "0198f1c2-0000-7000-8000-000000000000"}})},
    {name = "tests", title = "Tests", description = "Run the Lua tests your application's pack carries, inside the node, as the application: each test runs with the actor and the exact scope the person approved for the application, nothing more. Omit node for the existing caller-owned local delivery. With node, list and run only peer tests exposed to this authenticated sending node; run requires a stable idempotency_key, and status uses run_id on the same node. Local delivery still requires the person's approval. list names an application's tests; run starts a run and returns its run_id at once (filter keeps the tests whose id contains it); status with that run_id returns progress and, when complete, one result per test entry with its cases (pass, fail or skip, error, duration_ms) and totals. A test is a function.lua entry of meta.type test; the overlay guide's tests section shows one. A run keeps at most 64 tests, 512 cases and 2048 bytes per error text and reports any truncation; 16 runs are kept, a local run is readable only by the actor that started it, while peer status belongs to the authenticated sending node and rechecks exposure; an unknown local run_id is NOT_FOUND.",
        operation = "bee.gov.traits:tests_call",
        policies = {TOOL_POLICY_REFS.tests}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"operation"}, properties = {
            operation = {type = "string", enum = {"list", "run", "status"}},
            application = {type = "string", minLength = 1, maxLength = 160, description = "list and run: the application definition id (app.<overlay>:app) or the overlay id it was delivered from"},
            filter = {type = "string", minLength = 1, maxLength = 160, description = "list and run: keep the tests whose entry id contains this text"},
            run_id = {type = "string", minLength = 1, maxLength = 160, description = "status: the run_id run returned"},
            node = {type = "string", minLength = 1, maxLength = 160},
            idempotency_key = {type = "string", minLength = 1, maxLength = 128},
        }, examples = {{operation = "run", application = "tally"}, {operation = "status", run_id = "0198f1c2-0000-7000-8000-000000000000"}}}},
    {name = "process_run", title = "Run approved commands", description = "Run the command a person approved for this attempt through elevation request with process.exec: the approved command followed by these arguments, in the approved folder of this workspace, with only the host PATH in its environment. Pass the approval_id elevation status reported as granted. Returns the exit code and the combined stdout and stderr, at most 1 MiB per stream; a run past timeout_ms is stopped. Refused once the approval's time runs out or for any other command.",
        operation = "bee.gateway.binding:process_run",
        policies = {TOOL_POLICY_REFS.capability}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"approval_id"}, properties = {
            approval_id = {type = "string", minLength = 1, maxLength = 160},
            arguments = {type = "array", maxItems = 64, items = {type = "string", maxLength = 4096}},
            timeout_ms = {type = "integer", minimum = 1, maximum = 600000},
        }}},
    {name = "http_request", title = "Send approved web requests", description = "Send one HTTP request a person approved for this attempt through elevation request with http.api: the url must be under the approved https origin and path prefix and the method one of the approved methods. Pass the approval_id elevation status reported as granted. Returns status_code, headers and body; a response that arrived from outside the approved origin and path is withheld. Refused once the approval's time runs out.",
        operation = "bee.gateway.binding:http_request",
        policies = {TOOL_POLICY_REFS.capability}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"approval_id", "method", "url"}, properties = {
            approval_id = {type = "string", minLength = 1, maxLength = 160},
            method = {type = "string", enum = {"GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"}},
            url = {type = "string", minLength = 1, maxLength = 2048},
            headers = {type = "object"},
            body = {type = "string", maxLength = 1048576},
            timeout = {type = "number", minimum = 1, maximum = 60},
        }}},
    {name = "app_tools", title = "Use workspace application tools", consent = true, description = "Inspect the schemas and diagnostics of currently selected application tools. Activate an application's own trait to call its named tools. This inspection tool does not grant application access or execute application tools.",
        operation = "bee.node.binding:app_tools",
        policies = {TOOL_POLICY_REFS.app_tools}, annotations = {readOnlyHint = true, destructiveHint = false, idempotentHint = false, openWorldHint = false},
        schema = {type = "object", additionalProperties = false, properties = {
            node = {type = "string", minLength = 1, maxLength = 160},
            operation = {type = "string", enum = {"list", "call"}},
            tool = {type = "string", minLength = 1, maxLength = 64}, arguments = {type = "object"},
            idempotency_key = {type = "string", minLength = 1, maxLength = 128},
        }}},
    {name = "application_open", title = "Application open", consent = true, description = "Open an installed app on the person's desktop: the app opens in a window on the desktop the person shows for this agent's workspace, like an app the person starts. definition_id is the app's definition (an installed app's trait names it as application_ref); only apps applied and admitted in this workspace open. Arguments are literal launch strings the app reads as its arguments. A singleton app already running is brought forward and receives the arguments; a retry with the same idempotency_key returns the window the first attempt opened.", operation = "bee.node.binding:application_open",
        policies = {TOOL_POLICY_REFS.application_open}, annotations = WRITE_ANNOTATIONS,
        schema = {type = "object", additionalProperties = false, required = {"definition_id", "arguments", "idempotency_key"}, properties = {
            definition_id = {type = "string", minLength = 1, maxLength = 160},
            arguments = {type = "array", maxItems = 16, items = {type = "string", maxLength = 1024}},
            idempotency_key = {type = "string", minLength = 1, maxLength = 64},
        }}},
    {name = "workspace", title = "Arrange folders, desktops and windows", description = "See and arrange the person's folders, desktops and windows on this machine, or on an explicitly chosen remote Bee machine once the person approves the request in Needs you on that machine (scoped to list, desktops or arrange, bound to this agent and revocable). Unknown or ambiguous machines are rejected. list {node?} returns the machine's folders (workspaces), its desktops with whether a display shows each, and its windows with app, title, desktop, the session a window shows and whether you opened it. folder_add {path, label?, node?} registers an absolute folder as a workspace without granting filesystem access; desktop_create {title, workspace, key, node?} adds a desktop working in a workspace; desktop_rename {desktop, title, node?}; desktop_workspace {desktop, workspace, node?}; window_open {desktop, key, app or session, arguments?, node?} opens an installed app admitted in the desktop's workspace (without arguments for terminal, Agents or Needs you), or the Agents window of a local session on a desktop working in that session's workspace (start one with session_open first; reuses and surfaces an existing window for that session); window_move {window, desktop, node?}; window_close {window, node?} closes a window you opened. A repeated call with the same key returns what the first made with existing true, so running the same setup twice changes nothing; reusing a window key for a different app or arguments is refused. Renames, moves and folder_add of a known folder are no-ops when repeated. The person opens displays: run bee once per screen and each shows a desktop no other display shows.",
        operation = "bee.node.binding:workspace", policies = {TOOL_POLICY_REFS.workspace}, annotations = WRITE_ANNOTATIONS,
        schema = operation_schema("workspace", {
            node = {type = "string", minLength = 1, maxLength = 160}, path = {type = "string", minLength = 1, maxLength = 4096},
            label = {type = "string", minLength = 1, maxLength = 80}, title = {type = "string", minLength = 1, maxLength = 80},
            workspace = {type = "string", minLength = 1, maxLength = 160}, desktop = {type = "string", minLength = 1, maxLength = 160},
            window = {type = "string", minLength = 1, maxLength = 160}, key = {type = "string", minLength = 1, maxLength = 64},
            app = {type = "string", minLength = 1, maxLength = 160}, session = {type = "string", minLength = 1, maxLength = 256},
            arguments = {type = "array", maxItems = 16, items = {type = "string", maxLength = 1024}},
        }, {folder_add = {"path"}, desktop_create = {"title", "workspace", "key"}, desktop_rename = {"desktop", "title"},
            desktop_workspace = {"desktop", "workspace"}, window_open = {"desktop", "key"}, window_move = {"window", "desktop"},
            window_close = {"window"}},
            {{operation = "desktop_create", title = "API", workspace = "0198f1c20000700080000000000000aa", key = "api-desktop"},
                {operation = "window_open", desktop = "0198f1c2-0000-7000-8000-000000000000", app = "bee.apps.terminal.app:app", key = "api-terminal"}})},
}
-- The ten default session tools project the bee.sessions owner contracts.
for _, tool in ipairs(session_tools.tools(TOOL_POLICY_REFS.session, READ_ANNOTATIONS, WRITE_ANNOTATIONS)) do
    TOOLS[#TOOLS + 1] = tool
end
M.TOOLS = TOOLS
-- The typed output contract every tool result shares: ok names success, value
-- carries the operation's ids, cursors, statuses or diagnostics, and error is
-- the normalized shape {code, message, field, retryable, remedy} naming the
-- next call. Results travel both as text JSON and as structured content.
local ERROR_SCHEMA: Object = {type = "object", additionalProperties = false,
    properties = {
        code = {type = "string"}, message = {type = "string"},
        field = {type = "string"}, retryable = {type = "boolean"}, remedy = {type = "string"},
    }}
local function output_schema(value: Object): Object
    return {type = "object", additionalProperties = false, required = {"ok"},
        properties = {ok = {type = "boolean"}, value = value, error = ERROR_SCHEMA}}
end
local function array_schema(items: Object): Object
    return {type = "array", items = items}
end
local STRING_SCHEMA: Object = {type = "string"}
local BOOLEAN_SCHEMA: Object = {type = "boolean"}
local INTEGER_SCHEMA: Object = {type = "integer"}
local STRING_ARRAY_SCHEMA = array_schema(STRING_SCHEMA)
local JSON_VALUE_SCHEMA: Object = {anyOf = {
    {type = "object"}, {type = "array"}, {type = "string"},
    {type = "number"}, {type = "boolean"}, {type = "null"},
}}


local CAPABILITY_TOOL_SCHEMA: Object = {type = "object", additionalProperties = false,
    required = {"name", "description", "policies", "annotations"},
    properties = {name = STRING_SCHEMA, description = STRING_SCHEMA, policies = STRING_ARRAY_SCHEMA,
        annotations = {type = "object", additionalProperties = false,
            properties = {readOnlyHint = BOOLEAN_SCHEMA, destructiveHint = BOOLEAN_SCHEMA,
                idempotentHint = BOOLEAN_SCHEMA, openWorldHint = BOOLEAN_SCHEMA}}}}
local CAPABILITY_TRAIT_SCHEMA: Object = {type = "object", additionalProperties = false,
    required = {"id", "title", "tools"},
    properties = {id = STRING_SCHEMA, title = STRING_SCHEMA, tools = STRING_ARRAY_SCHEMA}}


local DELIVERY_DIAGNOSTIC_SCHEMA: Object = {type = "object", additionalProperties = false,
    required = {"code", "target", "message", "remedy"},
    properties = {code = STRING_SCHEMA, target = STRING_SCHEMA, message = STRING_SCHEMA, remedy = STRING_SCHEMA}}
local OUTPUT_SCHEMAS: {[string]: Object} = {
    profile = output_schema({type = "object"}),
    session = output_schema({type = "object"}),
    call_tool = output_schema(JSON_VALUE_SCHEMA),
    question = output_schema({type = "object"}),
    thread_read = output_schema({type = "object"}),
    thread_message = output_schema({type = "object"}),
    capabilities = output_schema({type = "object", additionalProperties = false,
        required = {"thread_id", "action_id", "revision", "digest", "tools", "traits", "allowed_traits",
            "active_traits", "thread_access", "authoring"},
        properties = {workspace_id = STRING_SCHEMA, thread_id = STRING_SCHEMA, action_id = STRING_SCHEMA,
            revision = INTEGER_SCHEMA, digest = STRING_SCHEMA, tools = array_schema(CAPABILITY_TOOL_SCHEMA),
            traits = array_schema(CAPABILITY_TRAIT_SCHEMA), allowed_traits = STRING_ARRAY_SCHEMA,
            active_traits = STRING_ARRAY_SCHEMA,
            requestable_access = {type = "object", additionalProperties = false, required = {"policy", "traits"},
                properties = {policy = STRING_SCHEMA, traits = STRING_ARRAY_SCHEMA}},
            thread_access = {type = "object", additionalProperties = false, required = {"thread_id", "note"},
                properties = {thread_id = STRING_SCHEMA, note = STRING_SCHEMA}},
            authoring = {type = "object", additionalProperties = false,
                required = {"guide_tool", "guide_operation", "preflight_tool", "preflight_operation", "note"},
                properties = {guide_tool = STRING_SCHEMA, guide_operation = STRING_SCHEMA, preflight_tool = STRING_SCHEMA,
                    preflight_operation = STRING_SCHEMA, note = STRING_SCHEMA}}}}),
    overlay = output_schema({type = "object"}),
    docs = output_schema({type = "object"}),
    components = output_schema({type = "object"}),
    delivery = output_schema({type = "object", additionalProperties = false,
        properties = {ready = {type = "boolean"}, staged = {type = "boolean"},
            plan_digest = STRING_SCHEMA, artifact_digest = STRING_SCHEMA, version = STRING_SCHEMA,
            snapshot_digest = STRING_SCHEMA, descriptor = {type = "object"},
            source_overlay_id = STRING_SCHEMA, component = STRING_SCHEMA, pending_migrations = INTEGER_SCHEMA,
            diagnostics = array_schema(DELIVERY_DIAGNOSTIC_SCHEMA), human_steps = STRING_ARRAY_SCHEMA,
            human_steps_where = {type = "object", additionalProperties = false,
                properties = {approve = STRING_SCHEMA, open = STRING_SCHEMA}},
            intent_id = STRING_SCHEMA, approval_id = STRING_SCHEMA, activation_phase = STRING_SCHEMA,
            activation_outcome = STRING_SCHEMA,
            activation_refusal = STRING_SCHEMA,
            plan_status = STRING_SCHEMA, review_status = STRING_SCHEMA, selected = BOOLEAN_SCHEMA,
            activation = {type = "object", additionalProperties = false,
                properties = {intent_id = STRING_SCHEMA, phase = STRING_SCHEMA, outcome = STRING_SCHEMA,
                    plan_digest = STRING_SCHEMA, diagnostics = JSON_VALUE_SCHEMA}}}}),
    publish = output_schema({type = "object"}),
    application_open = output_schema({type = "object"}),
    workspace = output_schema({type = "object"}),
    app_tools = output_schema(JSON_VALUE_SCHEMA),
    tests = output_schema({type = "object", additionalProperties = false,
        properties = {node = STRING_SCHEMA, run_id = STRING_SCHEMA, application = STRING_SCHEMA, state = {type = "string", enum = {"running", "complete", "interrupted"}}, error = STRING_SCHEMA,
            total = INTEGER_SCHEMA, progress = {type = "object", additionalProperties = false,
                properties = {done = INTEGER_SCHEMA, total = INTEGER_SCHEMA}},
            tests = array_schema({type = "object", additionalProperties = false,
                properties = {id = STRING_SCHEMA, suite = STRING_SCHEMA, timeout = STRING_SCHEMA}}),
            entries = array_schema({type = "object", additionalProperties = false,
                properties = {id = STRING_SCHEMA, suite = STRING_SCHEMA, error = STRING_SCHEMA, truncated = BOOLEAN_SCHEMA,
                    cases = array_schema({type = "object", additionalProperties = false,
                        properties = {name = STRING_SCHEMA, status = {type = "string", enum = {"pass", "fail", "skip"}},
                            error = STRING_SCHEMA, duration_ms = INTEGER_SCHEMA}})}}),
            totals = {type = "object", additionalProperties = false,
                properties = {passed = INTEGER_SCHEMA, failed = INTEGER_SCHEMA, skipped = INTEGER_SCHEMA, errors = INTEGER_SCHEMA}},
            truncated = {type = "object", additionalProperties = false, properties = {cases = INTEGER_SCHEMA}}}}),
    elevation = output_schema({type = "object", additionalProperties = false,
        properties = {approval_id = {type = "string"}, status = {type = "string"},
            grant_id = {type = "string"}, expires_at = {type = "string"}, authorization_epoch = {type = "integer"},
            tools = STRING_ARRAY_SCHEMA}}),
    process_run = output_schema({type = "object", additionalProperties = false,
        properties = {exit_code = INTEGER_SCHEMA, output = STRING_SCHEMA}}),
    http_request = output_schema({type = "object", additionalProperties = false,
        properties = {status_code = INTEGER_SCHEMA, headers = {type = "object"}, body = STRING_SCHEMA}}),
    hub_install = output_schema({type = "object"}),
    hub_publish = output_schema({type = "object"}),
}
for name, schema in pairs(session_tools.OUTPUT_SCHEMAS) do OUTPUT_SCHEMAS[name] = schema end
M.OUTPUT_SCHEMAS = OUTPUT_SCHEMAS
-- Each advertised tool carries its own annotations.
M.WRITE_ANNOTATIONS = WRITE_ANNOTATIONS
function M.tool(name: string): Tool?
    for _, tool in ipairs(TOOLS) do if tool.name == name then return tool end end
    return nil
end
-- Decodes one JSON-RPC request. A batch, a notification without an id, or
-- a wrong version is refused; the caller answers with a protocol error.
function M.decode(value: unknown): (Call?, string?)
    local object = bounds.object(value)
    if not object then return nil, "request must be one JSON-RPC object" end
    if object.jsonrpc ~= "2.0" then return nil, "jsonrpc must be 2.0" end
    local method = bounds.text(object.method, 64)
    if not method or method == "" then return nil, "method must be a short string" end
    local id = object.id
    local params: Object = {}
    if object.params ~= nil then
        local declared = bounds.object(object.params)
        if not declared then return nil, "params must be an object" end
        params = declared
    end
    if id == nil then
        if not method:find("^notifications/") then return nil, "id is required" end
        return {method = method, params = params, notification = true}, nil
    end
    if type(id) == "string" then return {id = id, method = method, params = params, notification = false}, nil end
    if type(id) == "number" then return {id = id, method = method, params = params, notification = false}, nil end
    return nil, "id must be a string or number"
end
function M.result(id: RpcId, result: unknown): Object
    return {jsonrpc = "2.0", id = id, result = result}
end
M.PARSE_ERROR = -32700
M.INVALID_REQUEST = -32600
M.METHOD_NOT_FOUND = -32601
M.INVALID_PARAMS = -32602
M.INTERNAL_ERROR = -32603
function M.failure(id: RpcId?, code: integer, message: string): Object
    return {jsonrpc = "2.0", id = id, error = {code = code, message = message}}
end
-- The orientation a connecting agent reads once: where answers live and the
-- one path an application or driver takes to the person's desktop. Each tool
-- it names is in the catalog; the session tool says how to reach one this
-- session does not list.
M.INSTRUCTIONS = table.concat({
    "Bee is the terminal desktop this session runs in; the person sees its windows and approves what you deliver.",
    "Look an answer up before reading source or guessing a signature: docs searches the platform documentation bundled with Bee"
        .. " (search a phrase, then read the id it returns) and, with web_search and web_read, the live documentation site; components inspects the installed registry and Hub packages,"
        .. " and capabilities reports the tools, traits and workspace this session holds.",
    "To build an application or a driver: call overlay with operation guide for the section index, read the sections"
        .. " the task needs, and take include_example for a complete working application. Author entries.json in your"
        .. " overlay, freeze it, run delivery preflight on the frozen snapshot, then delivery request. The person approves"
        .. " it in Needs you and it opens from the start menu; a new version is a new freeze and request. Run your"
        .. " application's tests with tests run, then tests status.",
    "A tool this session does not list may sit behind a trait: session read shows the traits, select activates an allowed"
        .. " one and request_access asks the person for one that is not allowed.",
}, "\n\n")

-- The refusal for a tool the binding does not list: the traits that carry the
-- tool and may be requested, and the exact session call that asks for one.
function M.unadmitted_message(name: string, traits: {{id: string, tools: {string}}}, requestable: {string}): string
    local owners: {string} = {}
    for _, trait in ipairs(traits) do
        if bounds.member(trait.id, requestable) and bounds.member(name, trait.tools) then owners[#owners + 1] = '"' .. trait.id .. '"' end
    end
    local base = "tool is not admitted for this binding"
    if #owners == 0 then
        return base .. "; call session with operation read to see the traits and tools this session can use"
    end
    return base .. "; call session with operation request_access and traits [" .. table.concat(owners, ", ")
        .. "], an idempotency_key and a reason, then poll operation access_status with the returned approval_id"
end

-- Trait selection changes the admitted tool set, so the list changes.
-- Clients re-list after session select; select names the new revision.
function M.initialize(instructions: string?): Object
    return {protocolVersion = M.PROTOCOL, capabilities = {tools = {listChanged = true}}, serverInfo = M.SERVER,
        instructions = instructions}
end
-- The tools a binding may call: the closed catalog filtered by the
-- binding's admitted tool names, in catalog order, each with its input and
-- output contracts.
function M.list(admitted: {string}): ToolList
    local allowed: {[string]: boolean} = {}
    for _, name in ipairs(admitted) do allowed[name] = true end
    local tools: {ListedTool} = {}
    for _, tool in ipairs(TOOLS) do
        if allowed[tool.name] then
            local output = OUTPUT_SCHEMAS[tool.name]
            assert(output, "missing output schema for " .. tool.name)
            tools[#tools + 1] = {name = tool.name, description = tool.description,
                inputSchema = tool.schema, outputSchema = output, annotations = tool.annotations}
        end
    end
    return {tools = tools}
end
M.MAX_APP_TOOL_REPLY_BYTES = 262144
type AppTool = {alias: string, ref: string, definition_id: string, description: string,
    input_schema: Object, output_schema: Object?, annotations: Object}
type AppDiagnostic = {code: string, tool: string, message: string}
type AppProjection = {listed: {Object}, tools: {[string]: AppTool}, diagnostics: {AppDiagnostic}}
-- app_projection: the application tools a discovery offers, under their own
-- names, as listed tools. A name a gateway tool or another surface tool
-- already holds is not projected and is reported instead.
function M.app_projection(discovered: unknown, taken: {string}): AppProjection
    local used: {[string]: boolean} = {session = true, call_tool = true}
    for _, name in ipairs(taken) do used[name] = true end
    local result: AppProjection = {listed = {}, tools = {}, diagnostics = {}}
    local value = bounds.object(discovered)
    local diagnostics = value and value.diagnostics or nil
    for _, raw in ipairs(type(diagnostics) == "table" and diagnostics or {}) do
        local item = bounds.object(raw)
        if item then
            result.diagnostics[#result.diagnostics + 1] = {code = tostring(item.code), tool = tostring(item.tool),
                message = tostring(item.message)}
        end
    end
    local tools = value and value.tools or nil
    for _, raw in ipairs(type(tools) == "table" and tools or {}) do
        local item = bounds.object(raw)
        local alias = item and bounds.line(item.alias, 64) or nil
        local ref = item and bounds.id(item.ref) or nil
        local definition = item and bounds.id(item.definition_id) or nil
        local description = item and bounds.text(item.description, 4096) or nil
        local input = item and bounds.object(item.input_schema) or nil
        local output = item and item.output_schema ~= nil and bounds.object(item.output_schema) or nil
        local annotations = item and bounds.object(item.annotations) or nil
        if alias and ref and definition and description and input and annotations then
            if used[alias] then
                result.diagnostics[#result.diagnostics + 1] = {code = "NAME_TAKEN", tool = alias,
                    message = alias .. " from " .. ref .. " is not offered: a gateway tool already holds that name"}
            else
                used[alias] = true
                result.tools[alias] = {alias = alias, ref = ref, definition_id = definition, description = description,
                    input_schema = input, output_schema = output, annotations = annotations}
                result.listed[#result.listed + 1] = {name = alias, description = description, inputSchema = input,
                    outputSchema = output_schema(output or JSON_VALUE_SCHEMA), annotations = annotations}
            end
        end
    end
    return result
end
function M.app_listing(projection: AppProjection, node: unknown?): Object
    local tools: {Object} = {}
    for _, item in ipairs(projection.listed) do
        local tool = projection.tools[tostring(item.name)]
        tools[#tools + 1] = {name = tool.alias, description = tool.description, application = tool.definition_id,
            function_id = tool.ref, node = node, input_schema = tool.input_schema, output_schema = tool.output_schema}
    end
    return {tools = tools, diagnostics = projection.diagnostics}
end
-- app_tool_arguments: the call's arguments, when they conform to the input
-- schema the tool advertises.
function M.app_tool_arguments(tool: AppTool, params: Object): (Object?, string?)
    local arguments = bounds.object(params.arguments == nil and {} or params.arguments)
    if not arguments then return nil, "tool arguments must be an object" end
    local failure = json_schema.validate(tool.input_schema, arguments)
    if failure then return nil, failure end
    return arguments, nil
end
-- app_tool_reply: nil when the application's reply is bounded and, on
-- success, conforms to the output schema the tool advertises.
function M.app_tool_reply(tool: AppTool, reply: unknown): string?
    local encoded = canonical.encode(reply, M.MAX_APP_TOOL_REPLY_BYTES)
    if not encoded or #encoded > M.MAX_APP_TOOL_REPLY_BYTES then
        return "the reply exceeds " .. tostring(M.MAX_APP_TOOL_REPLY_BYTES) .. " bytes"
    end
    local value = bounds.object(reply)
    local output = tool.output_schema
    if value and value.ok == true and output then
        local failure = json_schema.validate(output, value.value)
        if failure then return "the reply does not match the tool's output schema: " .. failure end
    end
    return nil
end
-- configured_arguments: a configured tool's arguments, when they conform to
-- the schema it advertises.
function M.configured_arguments(tool: Tool, params: Object): (Object?, string?)
    local arguments = bounds.object(params.arguments)
    if not arguments then return nil, "tool arguments must be an object" end
    local failure = json_schema.validate(tool.schema, arguments)
    if failure then return nil, failure end
    return arguments, nil
end
-- folded_arguments: a folded tool's arguments, when its operation takes each
-- field and they conform to the advertised schema.
function M.folded_arguments(tool: Tool, params: Object): (Object?, string?)
    local operation, _, invalid = part_arguments.operation_arguments(tool.name, params)
    if not operation then return nil, invalid end
    return M.configured_arguments(tool, params)
end
M.profile_arguments = M.folded_arguments
-- A tool result carries one text content block with the operation's JSON
-- reply plus the same reply as structured content; a refused call is a tool
-- error, not a protocol error.
function M.tool_result(text: string, is_error: boolean, structured: unknown?): Object
    local content: Object = {content = {{type = "text", text = text}}, isError = is_error}
    if structured ~= nil then content.structuredContent = structured end
    return content
end
-- One normalized tool error: code and message name the failure, field the
-- offending argument when one exists, retryable whether a retry may help,
-- and remedy the next call that unblocks the agent.
function M.tool_error(code: string, message: string, field: string?, retryable: boolean, remedy: string?): Object
    local error: Object = {code = code, message = message, retryable = retryable}
    if field ~= nil then error.field = field end
    if remedy ~= nil then error.remedy = remedy end
    return {ok = false, error = error}
end
return M
