# bee.hive

The cross-node call protocol. Every node runs one supervisor. A caller hands an
operation to the dispatch function, which runs with the caller's own authority
and sends it only when the caller holds `bee.hive.call.<op>`, the action named
after the operation, on the target node; the caller waits for the reply on a topic of its
own. A supervisor accepts operations only from a dispatch function: its own node's, or another node's, which speaks for that node. The supervisor authorizes
application operations against live admission, installed exposure and the
sending peer-node audience, then executes them inside the installed
application scope. `bee hive init` joins the Bee
nodes on a machine into one hive; `bee hive invite` on one machine and
`bee hive join TOKEN` on another join their hives. Each machine has a name, its host name
until `bee hive rename NAME` or the Bees window's `M` renames it, and the hive keeps the names of its
machines apart; the desktop shows nodes as `machine · folder`. The token carries every
endpoint the inviting machine is reachable at (LAN, Tailscale, virtual
interfaces); the joiner dials them concurrently, pins the first whose identity
matches the token, and the inviting machine dials back to verify the joiner's
address. The token's ten minutes bound only the join; the joined machine stays in the
hive, and bees running on either machine restart themselves to use it. Bees
remember the addresses of the other machine's nodes and use them as seeds.

| Entry | Responsibility |
|---|---|
| `bee.hive:hive` | The granted app-facing `hive.call` facade; no registry lookup grant is needed |
| `bee.hive.binding:call` | The protected host function behind the bounded `hive.call` capability |
| `bee.hive.binding:dispatch` | The one way an operation reaches a supervisor: checks the caller's grant, then sends; it declares no security of its own |
| `bee.hive:protocol` | The wire values and helpers: `call`, `admitted`, `decode_reply`, `ready`, `forwarded`, `forward`, `ok`, `fail`, `supervisor_name`, `node_of`, `clustered` |
| `bee.hive.service:supervisor` | The supervisor process, run as `bee.hive.service:supervisor_service` on `bee:workers` under the actor `bee.hive.supervisor` |
| `bee.hive.security` | Policies `supervisor`, `routing`, `routing_changes`, `caller` (which may call the dispatch function) and `messaging` |

## Protocol

- `protocol.call(node, op, args, timeout)` hands the dispatch function `{node, op, args, caller, reply_topic, ttl, deadline_ns}`, where `caller` is the PID the reply and any events go to. The dispatch function refuses an operation the caller's grants do not cover, with the refusal as the call's error; otherwise it resolves the supervisor of `node`, in a hive by waiting up to the TTL for its mesh-wide name `bee.hive.supervisor/<node>` (a command started with its node waits for that supervisor to serve), outside a hive through the node-local name `bee.hive.supervisor`, sends the request there and returns that supervisor's PID, the only sender whose reply a verified call accepts. The reply is `{ok, value?, error?}`; a missing reply within `timeout` returns an error. The additive fifth argument enables supervisor-sender verification and bounded reply decoding; the application facade always enables it and reports timeout as outcome unknown. The source deadline accompanies its remaining TTL; the receiver takes the earlier deadline, so queueing does not renew the caller’s wait. Older requests carrying only TTL retain their receiver-relative deadline. Across machines, clock skew can shorten the wait; the receiver never extends its TTL ceiling.
- An operation name is `<prefix>.<op>`. The supervisor reads `registry.entry` entries of `meta.type: bee.hive.route` with `data: {prefix, name}`, and hands `<op>` to the process registered node-locally as `name`. Operation `<prefix>.<op>` is guarded by the action `bee.hive.call.<prefix>.<op>`, so `node.list` needs `bee.hive.call.node.list` and `application.call` needs `bee.hive.call.application.call`; holding an owner action such as `bee.approvals.decide` never grants dispatching the operation of that name; an operation nobody holds the action for is refused at dispatch, and one the service does not serve is refused by the service. Two route entries claiming one prefix serve neither, and the supervisor logs both. Only the host declares routes: installed content carrying a route is refused. Routes follow registry commits. Stock routes: `node` to `bee.node`, `threads` to `bee.threads`, `sync` to `bee.sync` (marked `meta.sync: receiver`), and `approvals` to `bee.approvals`. Approvals uses an explicit operation map and destination approver authorization, with owner revision and digest checks retained.
- A routed service announces readiness with `protocol.ready(name)`; the supervisor accepts the announcement only from the process holding `name` on its node and monitors it. Requests for a service that is not running wait (up to 64 per service) until it announces; requests whose caller stopped waiting are dropped.
- The service receives the operation on the topic `bee.hive.forward` as `{op, args, caller, reply_topic, expires, peer?}`; `peer` names the node whose dispatch function sent it and is absent for an operation of this node's own callers. `protocol.forwarded(from, data)` accepts it only from this node's supervisor and returns `nil` otherwise. The approvals, threads and sync routes serve peers only. The service answers with `process.send(caller, reply_topic, protocol.ok(value))` or `protocol.fail(message)`.
- `protocol.node_of(pid)` is the node and host a PID names; the runtime names a function invocation's host `<function id>#lua.<generation>`. `protocol.admitted(from, node)` admits a sender whose host is `bee.hive.binding:dispatch#lua.<generation>`, with the sender's node as `peer` when it is another node.
- Trust: a node's runtime stamps the sender of every message its processes send, and another node receives that sender as stamped; the mesh does not bind a sender's node to the connection it arrived on. An invited machine's runtime is trusted; its apps are not.

## Application operations

An application declares `meta.application_ref`, an authored `meta.hive_service`
and a `meta.hive_operation` name, revision, input/output schemas and effect.
`application.call` resolves those declarations only inside the installed grant
owner's overlay. It requires live admission, an exact destination-approved
`hive.expose` grant and an audience admitting the authenticated sending node.
Queued calls repeat authorization. Four execution slots and a 64-call queue
bound the installed-scope executor. The Sessions contract supplies a trusted host-owned policy mapping: the receiver binds the
authenticated peer to its workspace and the person's live session allowance.
Other policy operations require their own trusted mapping; package operations
without an installed overlay remain fail-closed. See `docs/hive_sessions`.

App code imports `bee.hive:hive`; its granted `hive.call` host function bounds
exact destination nodes, workspaces, application addresses, services and
operations. Mutations require a bounded idempotency key. Durable destination
receipts replay completed results, reject changed requests and retain an
unknown outcome for interrupted work. A deadline ends waiting, not execution.

MCP `app_tools` and `tests` accept an optional node. Omission keeps local
behavior; peer discovery includes only live, exposed operations approved for
the sending node. Remote test runs use the existing runner and return a run_id
whose status is read on that node. See `docs/hive_test_sdk` and the overlay
guide section `hive_sdk` for the complete preflight-proven manifest.

Host services use explicit route entries, node-local registration,
`protocol.ready` and authenticated forwarded requests. They retain their own
domain authorization. Adding a legacy route is host composition, not an
application exposure grant.

Hive serializes demand for an explicit allowlist of host owners declared with
`meta.type: bee.process.demand`. A demand starts a supervised service, waits
for the registered owner to acknowledge readiness, and delivers a generation
with its requests. Quiet stop accepts only that owner's current generation.
Demand arriving during stop starts the owner after the supervised stop
completes. Hive and Node declare `lifecycle.requires` on the boot recovery service, a
`startup: complete` process the runtime runs after the bootloader; they start
only once it completes, and a failed completion fails boot. Node and transient
owners depend on resident Hive, so later starts do not rerun the bootloader or
restoration.

Contract 2 discovers approval effect consumers through registry metadata and
dispatches their durable terminal events to each registered demand owner.
Gateway installation and publication share one owner; activation retains its
own scope and owner. Configuration admission uses the same demand path and
recovers pending effects and unacknowledged events at boot. Consumer wakes start absent owners and survive quiet stop.
The approval authority, Hive receiver and delivery processes remain separate.

Within the services audit, excluding the concurrent approvals consolidation,
an idle node runs four resident owners: Hive, Node, Threads and Sync. Threads
runs outbound pump rounds as its own scoped task. Gateway, activation, test
execution, configuration admission, Docker and native supervision run only while work exists. Discovery
uses service metadata; backlog probes run under each declared domain actor
and scope. Supervision events, durable work and retry or pairing deadlines
drive owner lifetime.
