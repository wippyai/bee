# bee.threads

Durable threads in the node database `bee:db`. The `authority`,
`lifecycle`, `delivery`, `projection`, `carrier` and `approvals` contracts commit
typed records, membership and work lifecycle for rich threads. The
Sessions store keeps session state, immutable work, fenced turns and receipts
in the same record stream and transaction boundary; its callers must hold
`bee.threads.sessions_owner`. The public session
contracts live in `component/sessions`.

Apps declare session listening on an ordinary trait; see `docs/session_traits`.

The existing `authority` contract also exposes `search` and `timeline`:

```lua
search({scope = {thread_ids = {index_thread}}, query = "methane",
    kinds = {"observation"}, limit = 32, cursor = continuation})
timeline({thread_id = index_thread, after = 0, limit = 32})
timeline({thread_id = index_thread, cursor = continuation, limit = 32})
```

Search accepts 1–16 distinct thread IDs and returns `{items, total,
next_cursor?}`. Each item contains `{thread_id, record_id, sequence, kind,
record_ref, snippet, score}`. Only readable threads contribute matches, ranks or
counts. Timeline requires read authority on its thread and returns committed
records as `{items, next_cursor?}`. Continuations pin committed heads, exclude
later appends and recheck caller authority on every page; membership changes
require a fresh query. Listening alone does not authorize either operation.

## Slices

| Namespace | Responsibility |
|---|---|
| `bee.threads` | Contracts (`authority`, `lifecycle`, `delivery`, `projection`, `carrier`, `approvals`), the `types` and `record_types` libraries |
| `bee.drivers.records` | Pure typed decoders for the record families, capacity and sequence checks and canonical record envelopes; no I/O |
| `bee.threads.binding` | The local contract bindings (`authority_local`, `lifecycle_local`, `delivery_local`, `projection_local`, `approvals_local`, `carrier_local`) and their method functions |
| `bee.threads.service` | The `threads` owner process (service `service`) and the libraries behind the methods: access, authority, lifecycle, notices, sends, inbox, app alias and the Sessions `work_store` |
| `bee.threads.delivery` | Recipient obligations: claim batches, dispatch intent, acknowledgment, release, expiry, reconciliation; subscriptions with one outstanding page; `wait` |
| `bee.threads.projection` | The recap and status checkpoints folded from records and committed with their cursor |
| `bee.threads.carrier` | `claim`: a fenced carrier epoch per live attempt; `commit`: derived records and the next checkpoint in one transaction under epoch and revision; `checkpoint`: read |
| `bee.threads.approvals` | `ingress`: approval records |
| `bee.threads.persist` | The store: database access, typed readers, write transactions, owner incarnation and Sessions journal SQL |
| `bee.threads.migrations` | Immutable schema migrations |
| `bee.threads.sessions` | The public Sessions contracts, catalog and client |

The Sessions owner calls `bee.threads.persist:session_store` and
`bee.threads.persist:work_store` with its verified principal, inside the one
transaction of its operation. They hold the domain transitions and the
workspace grants each needs, and reach SQL through `bee.threads.persist:journal`,
whose typed rows are the columns the schema constrains. Journal records, work
indexes, turn fences and operation receipts commit or roll back together.

## Storage

Migrations are `function.lua` entries of `bee.threads.migrations` targeting
`bee:db` (see `component/persist`): `threads` (heads, members, records, commands,
actions, turns, settlements), `delivery` (obligations, claim batches,
deliveries, dispatch intents, subscriptions, pages), `carrier` (projection
checkpoints and the events carriers derived), `notices`, `sessions` (the session
journal), `action_inbox` (acceptance epochs, rules and ordered items), `app_alias`, `sessions_complete`
(the complete session journal schema) and `retired` (drops tables no operation
uses).
Records are stored as their canonical envelope; extracted columns mirror it.
Every mutation commits its membership checks, retry lookup, head increment,
record and indexes in one transaction; identical retries replay the stored reply
and changed requests conflict. Capacity for the terminal records still owed is
reserved before new work is admitted.

An interactive Session may use an existing workspace thread only when its authenticated application has active owner or participant membership, including a live broker-attested application family. Observer membership and workspace visibility alone do not authorize attachment.
