# Approvals

`bee.approvals` owns every question one Bee node puts to its person. It offers
three things: ask, decide and grants. See
[component/approvals](../component/approvals.md) for its namespaces and
[sync and inbox](sync_and_inbox.md) for how other nodes read it.

## Ask

`request` files one request. It names the authenticated requester, workspace,
kind (`permission` or `question`), host-selected approver policy, the exact
proposal, the typed review shown to the person, presentation (`inline`,
`dialog` or `inbox`) and expiry. The proposal's `ref` names the operation. The
host's list in `bee.approvals.binding:handlers` maps an operation to the owner
whose rows its decision writes; a request cannot name its own handler.

The proposal and its digest never change. The same requester and idempotency
key return the same request, and different content under that key conflicts.
`reviewed_digest` covers what the person read beside the proposal. A request
bound to a thread requires its requester to be an owner or participant when it
is filed.

States are `pending`, `decided`, `expired`, `withdrawn`, `superseded` and
`invalidated`; a decided request is `approved` or `denied`. `withdraw` and
`end_request` compare the pending revision and digests and return the
committed outcome when a decision wins the race.

Bounds: 32 pending requests per requester, 64 records per page, 8 KiB for a
proposal, 4 KiB for a response schema, ten minutes default lifetime, seven
days of retention for settled requests.

## Decide

`decide` is one transaction. It moves the request from pending to decided when
the revision, digests and deadline still match, writes the owner's rows
through that owner's handler, and appends the record to the bound thread that
wakes a waiting agent. Either all of it commits or none does. A handler
receives only its owner's scoped rows; it runs no SQL of its own, no calls and
no waits, and its refusal leaves the request pending. Expiry, withdrawal and
supersession tell the owner in the same way.

`decide_batch` settles up to 16 requests of one requester in one workspace in
one transaction; a failing item commits nothing. Two displays answering the
same request race one conditional update: the same answer replays the
decision and a different one conflicts. A decision is made on the node that
owns the request; a peer's display sends it there through Hive.

An approval is not an execution. External work belongs to each owner: it reads
its own rows after the commit and again at boot, performs what is missing and
reports the outcome on the request in the transaction that settles its rows.
A node that stops between the decision and the work finishes it when it starts.

## Grants

A grant records its holder, exact scope, workspace, expiry, uses left, issuer
and the request it came from. Only `bee.approvals` writes grants. A use and its
receipt commit with the operation they admit, and repeating one operation
spends one use. Revocation, expiry and exhaustion refuse any new use; the
receipt of a finished use still replays. Lasting authority needs a policy that
permits it.

`grant` lists, reads, checks and revokes. `list` accepts `workspace_id`,
`domain` and `after_id` and returns pages of 64 with `more` and
`next_id`. `revoke` needs the observed `expected_revision`. Listing the whole
node needs `bee.approvals.grants`; an approver sees the grants it gave and a
holder the grants it has. `check` tells the holder whether a grant is active.
`consume` spends one use of an approved request's grant under an effect key,
only for its requester in its workspace. The caller names the
`proposal_digest` the person read or, for a lease, the exact `scope` of the use.

A grant given to one agent connection is active only while that connection is,
and one given to a session ends with the session.

## Confirmations

`bee.approvals.app` holds the shared confirmation model and dialog. An app
files `bee.approvals:confirmation` for one exact target with a sixty-second
lifetime, and the person's Enter, Space, shortcut or click is recorded as the
decision with its gesture. The `local-confirmation` policy admits only the
asking application instance. A confirmation creates no grant and opens no
second prompt in Needs you. Escape withdraws it. A stop or close names the
exact running instance, so a replacement needs a new confirmation.

## Authority

The host decides who may answer: an approver needs `bee.approvals.decide` on
the workspace and a place in the request's approver policy. A peer identifies
a node, not a person; a user name, a mesh membership or possession of an inbox
row proves nothing. Approving native execution means execution as the
destination OS user.

## Agent questions

The additive MCP `question` tool uses the approval owner. `ask`
accepts a stable `idempotency_key`, `prompt`, `response_schema` and optional
`ttl_ms`. The gateway binds the authenticated workspace, thread and attempt;
the agent cannot select an approver policy or answer its own question. `read`
returns the same request and its schema-validated response. The requesting session receives the terminal outcome as a queued message;
denial, expiry and withdrawal finish the wait without an answer. A requester
without a session reads its request. `withdraw` supplies the observed revision and proposal/review digests and may add a one-line reason the request keeps.

Needs you presents a question card and an Answer action. The typed answer form
uses Library Configure's field declarations, parser, assignment and validation
with the shared UI widgets. Required fields, numbers, booleans and enum choices
retain their types. The owner independently validates the complete response
before committing it. The notice to the session includes the
answer, or the reason the question ended. An expired or withdrawn question
closes its open answer form when the inbox catches up.

## What the asking session hears

A request speaks for a session when the session filed it or a host component
with `bee.approvals.relay_session` filed it for that session. Each outcome is
queued once to the session as a message keyed by the request and revision, and
is owed until the session accepts it. The bound thread already holds the
outcome, so an agent waiting on the thread wakes with the decision.

## Inbox

The inbox is a projection over authorized owners. A client keeps one cursor per
owner and merges bounded pages; there is no global order. Wake notifications
are hints followed by owner `read_after` catch-up. Reads and decisions recheck
current audience and policy. Removing access clears cached sensitive details
and marks the owner unavailable when it cannot be queried.

The bundled `bee.approvals.inbox.app:app` reads the launch workspace and host-listed
workspaces through the approval owner, displays the proposed effect, target,
requester and expiry, and submits `decide` with the viewed revision and
proposal digest from the opened decision screen. New arrivals show a counted
desktop notice and briefly highlight it. Needs you opens beneath a window that
holds the keyboard. Enter opens the selected request; arrival, restoration and
navigation select a list card without arming a decision. `A` approves and `D`
denies only that opened card, after all its text has been displayed. A resize
or changed request clears this review when its text no longer fits. Permission
windows offer duration choices on that screen. `withdraw` is an explicit
requester operation; closing the app expires nothing. All displayed text and
keys are bounded and control characters are removed. A conflict or settled
state refreshes the owner's record and is never resubmitted. A lost answer is
recovered by reading the same request. The app's presentation cannot write
grants or bypass owner policy.

For workspace application installation, the detail pane also displays the
catalog-resolved capability set, the added or widened permission changes, and
combined data-flow lines. Narrowed and removed permissions are shown when a
new review is needed for another change. The host generates these lines from
its catalog; the app's request reason is not treated as approval wording.
A contained upgrade reuses the live installed grant without creating another
permission request, while widening creates a request for the new delta.

Presentation uses explicit requester, destination, scope, status and deadline
labels; color is only a secondary status cue. A pending network answer must
not look committed.

## Person-chosen approval windows

On an opened permission request, `A` allows once, `F` allows for 30 minutes,
`L` opens longer choices, and `D` denies. Longer choices are four hours, until
the end of the UTC day, and 24 hours; choices exceeding the opened request
policy ceiling are absent. The bundled host policies cap windows
at one day and retain the default ten-minute request lifetime. Permanent
"until revoked" windows require explicit host-policy `allow_permanent` opt-in.
Agents stores its peer consent in common approval-window Grants. Questions
still require their explicit response and cannot create an automatic window.

The screen states who asks, what the action grants, its duration and its
consequences. Each key decides only the opened request. Requests sharing a
requester or action do not join an implicit batch. The owner retains
`decide_batch` for callers that explicitly review every item. Its optional
`window_ttl_ms` creates one exact grant per distinct request scope; a mixed or
failing batch commits neither decisions nor grants.

A grant covers only the exact requester, workspace, policy and proposal scope
on the native node that owns the approval. Generic proposals require a complete
canonical match. Validated managed permission exchanges retain the exact
attempt/action, plan, adapter, tool and input digest while excluding the two
exchange correlation identifiers. No path wildcard, broader tool permission,
new attempt or other node is authorized. Registry metadata grants nothing.

`decide` accepts optional positive `window_ttl_ms` or `window_permanent=true`
on an approved permission without a response. `allow_grant` requires one of
these reviewed term choices. Windows bind the exact requester proposal;
separately reviewed subjects, scopes, evidence or continuations cannot create
windows. The owner checks the current policy cap or permanent opt-in, records who granted
it, when, and until when, and retains it durably. A matching new request settles
as approved by the grant in the request transaction and records its history,
feed change and thread notices. Its view carries `window_grant` and
`allowed_by_grant`; Needs you displays "allowed by your 30 min grant" (or the
chosen duration). Each request still spends its own use and has its own
lifetime. Restart preserves the window.

At exact expiry the next request is pending again and its view has `reallow=true`.
The same screen offers Re-allow for 30 minutes, Re-allow longer, Allow once and
Deny, subject to the current policy cap. `U` lists your active grants on the
local authoritative node; `X` revokes the selected grant immediately. The owner
operation `grant` supports `{operation="list", workspace_id, after_id?}` and
`{operation="revoke", grant_id, expected_revision, workspace_id?}`. Listing
returns `grants` in every state, `more` and `next_id` for pages of 64. Another
approver cannot revoke your grant. Revocation stops later automatic decisions
and leaves the ones already committed. Grant administration is node-local and
declares no Hive operation.

## Conditional carrier permission exchange

The carrier can represent a harness permission prompt as an approval-bound
exchange when the host launch policy selects a measured permission adapter,
acceptance record and approver policy. Shipped profiles leave this exchange
disabled until the host has the required acceptance. The request identity is
the carrier observation event key; the proposal digest, approval idempotency
key, effect key and input write ID are derived from the owner, attempt and
permission identity. The carrier records intent before requesting approval,
spends the approval's one use for that effect and sends one deterministic
response through the carrier write path.

A denial or expiry may be sent only while that exchange is waiting and the
adapter supports it. After attempt settlement nothing is dispatched. A
replacement carrier recovers the approval and pending write from its
checkpoint and asks the fenced runner for status before a first dispatch.
Unknown runner state leaves the write uncertain. Transcript presence or a
permission adapter's eligibility never authorizes an effect by itself.

Accepted driver permission requests carry origin identities alongside
the exact tool, input digest, plan and adapter measurement. Claude window/stdio,
Codex window, Agy gates, Grok headless ACP, Muse hooks and the OpenCode window
observer share the same durable exchange. A recorded decision produces one
response write; retries replay the recorded response. Codex and OpenCode batch
contexts and Grok windows retain provider permission handling. Agy's independent
command checks remain provider-owned. Session details show the selected mode and
the descriptor's context-specific ownership explanation.

The gateway revokes or seals a binding and withdraws the pending requests that
came from it in one transaction. A request
naming a revoked or sealed binding as its origin is refused, so none arrives
after the end. Replays of existing requests return their committed outcomes,
including decisions that won the race. Other bindings and replacement carrier
epochs keep their own authority. A carrier withdraws its pending approval
before closing the exchange and uses the committed outcome of that race.

## Runtime leases

A permission request for `bee.approvals:runtime-lease` carries
`{subject, workspace_id, tool, input_digest, expires_ms, max_uses}`; the
digest is lowercase SHA-256, expiry is within 30 days and uses are 1 to 10000.
Approval grants the lease to its subject. The subject spends a use with
`consume({approval_id, workspace_id, scope, effect_key})`, where `scope` is
`{type="exact", parameters={tool, input_digest}}`, and lists its leases with
`grant({operation="list", workspace_id, domain="runtime_lease"})`. The
permission exchange uses a matching lease before asking again, and a denial
still wins.

## Storage

Three tables: requests, grants and grant uses. Do not put passwords,
enrollment secrets, live PIDs or credentials in prompts, reviews or display
text.
