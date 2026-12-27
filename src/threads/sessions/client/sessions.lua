-- MIT. The public sessions client for Lua applications and tools. It calls the
-- bee.sessions owner contracts as the calling process's own actor and returns
-- typed values or a typed Fault; it grants no authority and selects no identity.
-- The owner validates every request; a peer bee's answer is checked where it
-- enters this one.
--
-- Every mutation carries a caller-owned operation key. Bee does not expose a
-- durable application event identity to this client, so keys are explicit.
local contract = require("contract")
local bounds = require("bounds")
local protocol = require("protocol")
local profiles = require("profiles")
local seam = require("seam")
local M = {}

M.SESSIONS = "bee.threads.sessions:contract"
M.CATALOG = "bee.threads.sessions:catalog"

type Fault = protocol.Fault
type WorkAwait = protocol.WorkAwait
type OperationAwait = protocol.OperationAwait
type AnyAwait = protocol.AnyAwait
type JoinAwait = protocol.JoinAwait
type Input = string | {schema: string, value: unknown}
type ProfileRef = protocol.ProfileRef
type Addressed = {incarnation: integer, ref: (unknown) -> string}
type Observable = {ref: (unknown) -> string}
type WorkArg = string | Addressed
type SessionArg = string | Addressed
type JoinPolicy = "all_success" | "all_settled" | "first_success" | "quorum"
type CatalogKind = "definition" | "profile"

type AwaitOptions = {node: string?, timeout_ms: integer?}
type CancelOptions = {node: string?, work: WorkArg?, incarnation: integer?, reason: string?, operation_key: string}
type CloseOptions = {node: string?, session: SessionArg?, incarnation: integer?, operation_key: string}
type RemoveOptions = {node: string?, session: SessionArg?, history: boolean?, operation_key: string}
type RenameOptions = {node: string?, session: SessionArg?, name: string, operation_key: string}
type SendOptions = {node: string?, session: SessionArg?, incarnation: integer?, input: Input, output: string?, operation_key: string}
type OpenOptions = {overrides: profiles.Overrides?, node: string?, definition: string, profile: ProfileRef?, workdir: protocol.Workdir?, workspace: string?, operation_key: string}
type CallOptions = {overrides: profiles.Overrides?, node: string?, definition: string, profile: ProfileRef?, workdir: protocol.Workdir?, workspace: string?, input: Input?, output: string?,
    timeout_ms: integer?, operation_key: string}
type ClientAwaitOptions = {node: string?, subject: string | Observable, timeout_ms: integer?}
type JoinOptions = {node: string?, works: {WorkArg}, policy: JoinPolicy?, quorum: integer?, timeout_ms: integer?,
    operation_key: string}
type ListOptions = {node: string?, filter: {lifecycle: string?, activity: string?, workspace: string?, definition: string?}?, cursor: string?}
type HistoryOptions = {node: string?, session: string, cursor: integer?, limit: integer?}
type CatalogOptions = {node: string?, definition_ref: string?, query: string?, sort: "name" | "driver"?, kind: CatalogKind?, include_unavailable: boolean?, cursor: string?}

type Operation = {receipt: protocol.ControlReceipt, ref: (Operation) -> string,
    await: (Operation, AwaitOptions?) -> (OperationAwait?, Fault?)}
type Work = {receipt: protocol.WorkReceipt?, session: string, incarnation: integer, ref: (Work) -> string,
    await: (Work, AwaitOptions?) -> (WorkAwait?, Fault?),
    cancel: (Work, CancelOptions) -> (Operation?, Fault?),
    state: (Work) -> (protocol.WorkState?, Fault?)}
type Session = {receipt: protocol.OpenReceipt?, snapshot: protocol.SessionSnapshot, incarnation: integer,
    ref: (Session) -> string,
    send: (Session, SendOptions) -> (Work?, Fault?),
    await: (Session, Work, AwaitOptions?) -> (WorkAwait?, Fault?),
    close: (Session, CloseOptions) -> (Operation?, Fault?),
    remove: (Session, RemoveOptions) -> (protocol.Removal?, Fault?),
    rename: (Session, RenameOptions) -> (protocol.Rename?, Fault?),
    get: (Session) -> (Session?, Fault?),
    history: (Session, {cursor: integer?, limit: integer?}?) -> (protocol.HistoryPage?, Fault?)}
type Call = {work: Work, observation: WorkAwait}

type Client = {
    run: (Client, CallOptions) -> (Work?, Fault?),
    open: (Client, OpenOptions) -> (Session?, Fault?),
    call: (Client, CallOptions) -> (Call?, Fault?),
    send: (Client, SendOptions) -> (Work?, Fault?),
    cancel: (Client, CancelOptions) -> (Operation?, Fault?),
    close: (Client, CloseOptions) -> (Operation?, Fault?),
    remove: (Client, RemoveOptions) -> (protocol.Removal?, Fault?),
    rename: (Client, RenameOptions) -> (protocol.Rename?, Fault?),
    await: (Client, ClientAwaitOptions) -> (AnyAwait?, Fault?),
    join: (Client, JoinOptions) -> (JoinAwait?, Fault?),
    get: (Client, string) -> (Session?, Fault?),
    work: (Client, string) -> (Work?, Fault?),
    list: (Client, ListOptions?) -> (protocol.ListPage?, Fault?),
    history: (Client, HistoryOptions) -> (protocol.HistoryPage?, Fault?),
    catalog: (Client, CatalogOptions?) -> (protocol.CatalogPage?, Fault?),
}

type Request = {[string]: unknown}

local function call_owner(id: string, method: string, request: Request): (unknown, string?)
    local definition, get_error = contract.get(id)
    if not definition then return nil, "contract " .. id .. ": " .. tostring(get_error) end
    local instance, open_error = definition:open(seam.call("bee.contract.binding", {contract = id}))
    if not instance then return nil, "open " .. id .. ": " .. tostring(open_error) end
    local raw, call_error = (instance)[method](instance, request)
    if call_error ~= nil then return nil, tostring(call_error) end
    return raw, nil
end

-- ask reads: the owner's value, its Fault, or an owner that cannot be reached.
local function ask(id: string, method: string, request: Request, key: string?): (unknown, Fault?)
    local raw, transport = call_owner(id, method, request)
    if transport then
        -- A mutation whose reply is lost has an unknown outcome to recover by key.
        if key then return nil, protocol.fault("UNKNOWN_OUTCOME", transport, "same_key", key) end
        return nil, protocol.fault("UNAVAILABLE", transport, "refresh", nil)
    end
    local reply = raw :: {ok: boolean, value: unknown, error: Fault}
    if not reply.ok then return nil, protocol.raised(reply.error) end
    return reply.value, nil
end

-- ref_of is the ref of a string or handle argument.
local function ref_of(value: unknown): unknown
    if type(value) ~= "table" or type(value.ref) ~= "function" then return value end
    return value.ref(value)
end

local function incarnation_of(explicit: integer?, handle: unknown): integer?
    if type(handle) == "table" then return handle.incarnation end
    return explicit
end

local function new_client(node: string?): Client
    local client: Client
    local function read(id: string, method: string, request: Request, selected: string?): (unknown, Fault?)
        request.node = selected or node
        return ask(id, method, request, nil)
    end
    -- change sends one mutation under the key its caller owns.
    local function change(method: string, request: Request, key: string?, selected: string?): (unknown, Fault?)
        if key == nil then return nil, protocol.fault("KEY_REQUIRED", "pass an explicit operation_key for every mutation", "never", nil) end
        request.operation_key, request.node = key, selected or node
        return ask(M.SESSIONS, method, request, key)
    end
    local function observe(ref: unknown, options: AwaitOptions?, selected: string?): (unknown, Fault?)
        return read(M.SESSIONS, "await", {subject = ref, timeout_ms = options and options.timeout_ms}, selected)
    end

    local function operation_handle(receipt: protocol.ControlReceipt, selected: string?): Operation
        return {receipt = receipt, ref = function(_: Operation): string return receipt.operation end,
            await = function(_: Operation, options: AwaitOptions?): (OperationAwait?, Fault?)
                local value, failure = observe(receipt.operation, options, selected)
                return value :: OperationAwait?, failure
            end}
    end

    local function work_handle(ref: string, session: string, incarnation: integer, receipt: protocol.WorkReceipt?, selected: string?): Work
        return {receipt = receipt, session = session, incarnation = incarnation, ref = function(_: Work): string return ref end,
            await = function(_: Work, options: AwaitOptions?): (WorkAwait?, Fault?)
                local value, failure = observe(ref, options, selected)
                return value :: WorkAwait?, failure
            end,
            cancel = function(_: Work, options: CancelOptions): (Operation?, Fault?)
                return client:cancel({work = ref, incarnation = incarnation, reason = options.reason, node = selected, operation_key = options.operation_key})
            end,
            state = function(_: Work): (protocol.WorkState?, Fault?)
                local value, failure = read(M.SESSIONS, "get", {work = ref}, selected)
                if failure then return nil, failure end
                return (value :: {value: protocol.WorkState}).value, nil
            end}
    end

    local function session_handle(snapshot: protocol.SessionSnapshot, receipt: protocol.OpenReceipt?, selected: string?): Session
        local ref, incarnation = snapshot.session, snapshot.incarnation
        return {receipt = receipt, snapshot = snapshot, incarnation = incarnation, ref = function(_: Session): string return ref end,
            send = function(_: Session, options: SendOptions): (Work?, Fault?)
                return client:send({session = ref, incarnation = incarnation, input = options.input, output = options.output,
                    operation_key = options.operation_key, node = selected})
            end,
            await = function(_: Session, work: Work, options: AwaitOptions?): (WorkAwait?, Fault?)
                if work.session ~= ref then
                    return nil, protocol.fault("INVALID", "work " .. work:ref() .. " does not belong to session " .. ref, "never", nil)
                end
                return work:await(options)
            end,
            close = function(_: Session, options: CloseOptions): (Operation?, Fault?)
                return client:close({session = ref, incarnation = incarnation, operation_key = options.operation_key, node = selected})
            end,
            remove = function(_: Session, options: RemoveOptions): (protocol.Removal?, Fault?)
                return client:remove({session = ref, history = options.history, operation_key = options.operation_key, node = selected})
            end,
            rename = function(_: Session, options: RenameOptions): (protocol.Rename?, Fault?)
                return client:rename({session = ref, name = options.name, operation_key = options.operation_key, node = selected})
            end,
            get = function(_: Session): (Session?, Fault?)
                local value, failure = read(M.SESSIONS, "get", {session = ref}, selected)
                if failure then return nil, failure end
                return session_handle((value :: {value: protocol.SessionSnapshot}).value, nil, selected), nil
            end,
            history = function(_: Session, options: {cursor: integer?, limit: integer?}?): (protocol.HistoryPage?, Fault?)
                return client:history({session = ref, cursor = options and options.cursor, limit = options and options.limit, node = selected})
            end}
    end

    local function spec_of(options: OpenOptions | CallOptions): Request
        return {definition = options.definition, profile = options.profile, workdir = options.workdir, workspace = options.workspace, overrides = options.overrides}
    end
    client = {
        open = function(_: Client, options: OpenOptions): (Session?, Fault?)
            local value, failure = change("open", {spec = spec_of(options)}, options.operation_key, options.node)
            if failure then return nil, failure end
            local receipt = value :: protocol.OpenReceipt
            -- Resuming a conversation answers the approval it waits for instead.
            if not receipt.snapshot then
                return nil, protocol.fault("APPROVAL_REQUIRED", "resuming this conversation waits for approval in Needs you", "never", options.operation_key)
            end
            return session_handle(receipt.snapshot, receipt, options.node or node), nil
        end,
        run = function(_: Client, options: CallOptions): (Work?, Fault?)
            local value, failure = change("run", {spec = spec_of(options), input = options.input, output = options.output}, options.operation_key, options.node)
            if failure then return nil, failure end
            local receipt = value :: protocol.WorkReceipt
            return work_handle(receipt.work, receipt.session, 1, receipt, options.node or node), nil
        end,
        call = function(_: Client, options: CallOptions): (Call?, Fault?)
            local work, run_fault = client:run(options)
            if not work then return nil, run_fault end
            local observation, await_fault = work:await({timeout_ms = options.timeout_ms})
            if not observation then return nil, await_fault end
            return {work = work, observation = observation}, nil
        end,
        send = function(_: Client, options: SendOptions): (Work?, Fault?)
            local incarnation = incarnation_of(options.incarnation, options.session)
            local value, failure = change("send", {session = ref_of(options.session), input = options.input, output = options.output,
                expected_incarnation = incarnation}, options.operation_key, options.node)
            if failure then return nil, failure end
            local receipt = value :: protocol.WorkReceipt
            return work_handle(receipt.work, receipt.session, incarnation or 1, receipt, options.node or node), nil
        end,
        cancel = function(_: Client, options: CancelOptions): (Operation?, Fault?)
            local value, failure = change("cancel", {work = ref_of(options.work), reason = options.reason,
                expected_incarnation = incarnation_of(options.incarnation, options.work)}, options.operation_key, options.node)
            if failure then return nil, failure end
            return operation_handle(value :: protocol.ControlReceipt, options.node or node), nil
        end,
        close = function(_: Client, options: CloseOptions): (Operation?, Fault?)
            local value, failure = change("close", {session = ref_of(options.session),
                expected_incarnation = incarnation_of(options.incarnation, options.session)}, options.operation_key, options.node)
            if failure then return nil, failure end
            return operation_handle(value :: protocol.ControlReceipt, options.node or node), nil
        end,
        remove = function(_: Client, options: RemoveOptions): (protocol.Removal?, Fault?)
            local value, failure = change("remove", {session = ref_of(options.session), history = options.history}, options.operation_key, options.node)
            return value :: protocol.Removal?, failure
        end,
        rename = function(_: Client, options: RenameOptions): (protocol.Rename?, Fault?)
            local value, failure = change("rename", {session = ref_of(options.session), name = options.name}, options.operation_key, options.node)
            return value :: protocol.Rename?, failure
        end,
        await = function(_: Client, options: ClientAwaitOptions): (AnyAwait?, Fault?)
            local value, failure = observe(ref_of(options.subject), {timeout_ms = options.timeout_ms}, options.node)
            return value :: AnyAwait?, failure
        end,
        join = function(_: Client, options: JoinOptions): (JoinAwait?, Fault?)
            local listed = bounds.array(options.works, protocol.MAX_ITEMS)
            if not listed then
                return nil, protocol.fault("INVALID", "works must be a list of at most " .. tostring(protocol.MAX_ITEMS) .. " works", "never", options.operation_key)
            end
            local works: {unknown} = {}
            for index, work in ipairs(listed) do works[index] = ref_of(work) end
            local value, failure = change("join", {works = works, policy = options.policy, quorum = options.quorum, timeout_ms = options.timeout_ms},
                options.operation_key, options.node)
            return value :: JoinAwait?, failure
        end,
        get = function(_: Client, ref: string): (Session?, Fault?)
            local value, failure = read(M.SESSIONS, "get", {session = ref}, nil)
            if failure then return nil, failure end
            return session_handle((value :: {value: protocol.SessionSnapshot}).value, nil, node), nil
        end,
        work = function(_: Client, ref: string): (Work?, Fault?)
            local value, failure = read(M.SESSIONS, "get", {work = ref}, nil)
            if failure then return nil, failure end
            local state = (value :: {value: protocol.WorkState}).value
            local owner, owner_fault = client:get(state.session)
            if not owner then return nil, owner_fault end
            return work_handle(ref, state.session, owner.incarnation, nil, node), nil
        end,
        list = function(_: Client, options: ListOptions?): (protocol.ListPage?, Fault?)
            local value, failure = read(M.SESSIONS, "list", {filter = options and options.filter, cursor = options and options.cursor}, options and options.node)
            return value :: protocol.ListPage?, failure
        end,
        history = function(_: Client, options: HistoryOptions): (protocol.HistoryPage?, Fault?)
            local value, failure = read(M.SESSIONS, "history", {session = options.session, cursor = options.cursor, limit = options.limit}, options.node)
            return value :: protocol.HistoryPage?, failure
        end,
        catalog = function(_: Client, options: CatalogOptions?): (protocol.CatalogPage?, Fault?)
            local request: Request = {}
            for name, value in pairs(options or {}) do request[name] = value end
            local value, failure = read(M.CATALOG, "list", request, options and options.node)
            return value :: protocol.CatalogPage?, failure
        end,
    }
    return client
end

function M.client(options: {node: string?}?): Client return new_client(options and options.node) end
local ambient_client = new_client()

function M.open(options: OpenOptions): (Session?, Fault?) return ambient_client:open(options) end
function M.run(options: CallOptions): (Work?, Fault?) return ambient_client:run(options) end
function M.call(options: CallOptions): (Call?, Fault?) return ambient_client:call(options) end
function M.send(options: SendOptions): (Work?, Fault?) return ambient_client:send(options) end
function M.cancel(options: CancelOptions): (Operation?, Fault?) return ambient_client:cancel(options) end
function M.close(options: CloseOptions): (Operation?, Fault?) return ambient_client:close(options) end
function M.remove(options: RemoveOptions): (protocol.Removal?, Fault?) return ambient_client:remove(options) end
function M.rename(options: RenameOptions): (protocol.Rename?, Fault?) return ambient_client:rename(options) end
function M.await(options: ClientAwaitOptions): (AnyAwait?, Fault?) return ambient_client:await(options) end
function M.join(options: JoinOptions): (JoinAwait?, Fault?) return ambient_client:join(options) end
function M.get(ref: string): (Session?, Fault?) return ambient_client:get(ref) end
function M.work(ref: string): (Work?, Fault?) return ambient_client:work(ref) end
function M.list(options: ListOptions?): (protocol.ListPage?, Fault?) return ambient_client:list(options) end
function M.catalog(options: CatalogOptions?): (protocol.CatalogPage?, Fault?) return ambient_client:catalog(options) end

return M
