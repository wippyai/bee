# Part 1 contract

Branch: `refactor-installs`. Baseline: gov 22,005; whole src 145,712 Lua+YAML lines.
Implementation contract; decisions below supersede the initial G7 stop.
The requested external copy is `bee-notes/os-design/part1-contract.md`.
Old alpha installation history and separate lease machinery disappear; application data stays.

## Owners and public records
Names below are module exports; consumers import them, never redeclare their shapes.
`Id`, `Digest`, `Bytes` are validated strings; `Generation` is a nonnegative safe integer.
Serialized bytes are decoded only at artifact/storage/transport boundaries.
Unknown is confined to runtime entry data and boundary inputs; owner records are imported.

`artifact.lua` owns:
```text
Origin = {node: Id, component: string, version: string, maker: string}
Artifact = {digest: Digest, bytes: Bytes, title: string, origin: Origin}
```
Artifact entries are {id: string, kind: string, meta: Meta, data: {[string]: unknown}}.
Admission decodes authority fields once into EntryFacts; downstream code uses facts and Review.
EntryFacts owns modules, policies, groups, actor, type, command, role, application_ref, bindings, targets and migrations.

`admission.lua` owns:
```text
Refusal = {code: string, target: Id?, message: string, remedy: string}
Slot = {workspace: Id, name: Id}
Database = {name: string, id: Id, path: string}
Policy = {id: Id, canonical_body: Bytes}
Binding = {entry: Id, contract: Id, methods: {string}, policies: {Id}}
Requirement = {id: Id, entry: Id, path: string, canonical_value: Bytes}
Migration = {id: Id, database: Id, ordinal: integer, source: Bytes, dependencies: {Id}}
Dependency = {component: string, version: string, digest: Digest}
Folder = {id: Id, root: string, subpath: string, access: "read"|"write"}
Profile = {id: Id, slot: Slot, owner: Id, kinds: {string}, modules: {string},
  types: {string}, names: {Id}, policies: {Policy}, databases: {Database}, folders: {Folder}}
Follow = boolean; origin belongs to artifact.Origin
Review = {version: integer, slot: Slot, owner: Id, artifact: Digest, title: string,
  origin: artifact.Origin, profile: Id, policies: {Policy}, bindings: {Binding},
  requirements: {Requirement}, databases: {Database}, folders: {Folder},
  migrations: {Migration}, dependencies: {Dependency},
  applications: {Id}, drivers: {Id}, roles: {Id}, commands: {string}, follow: Follow?}
```
Policy and requirement values are typed decoded facts, not separately canonicalized blobs.
Only artifact and approved Review receive a canonical encoding and digest.
Review equality is structural over normalized values, including expanded policy bodies.
Admission reads host ceilings by exact ID from `src/gov/_index.yaml`.
It checks kinds, modules, names, types, actors/groups, bindings, requirement targets,
roles, commands, application_ref, protected entries and resolved dependency closure.
Every installation source and boot uses `admission(artifact, profile) -> Review | Refusal`.
Presence, sort order, a group, or a matching type never establishes authority.

`install.lua` owns:
```text
Install = {slot: admission.Slot, generation: Generation, wanted_digest: Digest?,
  approval_id: Id?, review: admission.Review?, applied_digest: Digest?,
  applied_review: admission.Review?, previous_digest: Digest?, previous_review: admission.Review?,
  problem: admission.Refusal?, follow: boolean}
Proposal = {slot: admission.Slot, expected_generation: Generation,
  artifact: Digest, review: admission.Review}
Choice = {slot: admission.Slot, expected_generation: Generation,
  operation: "install"|"remove"|"back", proposal: Proposal?}
Outcome = {install: Install, phase: "waiting for you"|"installed"|"left out"|"removed"}
```

## Tables and operations
`artifact(digest TEXT PRIMARY KEY, bytes BLOB, title TEXT, origin TEXT)` is immutable.
`install(workspace TEXT, slot TEXT, generation INTEGER, wanted_digest TEXT NULL,
approval_id TEXT NULL, review TEXT NULL, applied_digest TEXT NULL, applied_review TEXT NULL,
previous_digest TEXT NULL, previous_review TEXT NULL, problem TEXT NULL,
follow INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(workspace,slot))` stores current intent.
JSON columns decode into the owner records above. Digests reference artifact rows.
Removal retains a generation tombstone, stable database identity and successful-version evidence.
`database(workspace,slot,name,id,path)` outlives removal; each dedicated SQLite DB owns its ledger.
One database-level baseline gate refuses older databases once with a start-fresh message.
Choosing an older version never runs down migrations or erases application data.
G4: previous_digest/review advance only on successful replacement of an applied version.
Back refuses plainly when the newer version ran migrations absent from the older artifact.

Public signatures (typed errors are admission.Refusal):
```text
artifact.decode(bytes: Bytes, expected: Digest?) -> Artifact | Refusal
artifact.save(artifact: Artifact) -> Digest | Refusal
admission.admission(artifact: Artifact, profile: Profile) -> Review | Refusal
install.propose(proposal: Proposal) -> Outcome | Refusal
install.choose(choice: Choice) -> Outcome | Refusal
install.get(slot: Slot) -> Install | Refusal
install.list(workspace: Id) -> {Install} | Refusal
reconcile.reconcile(slot: Slot) -> Outcome | Refusal
approval.exchange(proposal: Proposal, approval_id: Id?) -> Outcome | Refusal
author.freeze(workspace: Id, overlay: Id, revision: Generation) -> Artifact | Refusal
share.send(node: Id, artifact: Artifact) -> Digest | Refusal
```
Reconcile serializes per slot and fences publication against generation and host semantic changes.
Wake on committed intent, boot, approval events, registry/dependency changes and follow notifications.
Subscribe before reading initial state; drain durable outstanding work; no polling loop.
Refusal removes an existing overlay, persists its remedy and lets boot continue.
Migrations use wippy/migration against only the app's dedicated database; auto-start stays refused.

## Approval exception explicitly permitted for Part 1
Existing approvals owns its transaction (`binding/service.lua:106-124`) and decision settlement
(`binding/decisions.lua:162`); it exposes no install-row participant to the public request API.
Keep all request/effect integration inside the single `approval.exchange` function.
Its pending implementation must use durable approval delivery and generation-checked application;
two commits must never be described as atomic. No approvals schema redesign in this part.
Part 2 must invoke a host-listed install participant inside the same decision transaction,
passing a scoped repository, atomically compare generation and write wanted/review/approval,
and commit the durable wake with that decision; acknowledge delivery after effect settlement.

## Proposed file budgets (gov Lua+YAML total 8,000; tests excluded)
`_index.yaml` 700; `schema.lua` 100; `artifact.lua` 450; `admission.lua` 1,800;
`capabilities.lua` 850; `materialize.lua` 600; `migrate.lua` 300; `store.lua` 450;
`install.lua` 650; `approval.lua` 100; `reconcile.lua` 250; `author.lua` 700;
`share.lua` 150; `super_edit.lua` 400; `client.lua` 300; `guide.lua` 200.
Callers to move: Library, gateway security/installation, hub publication/plan/migration runner,
node catalog/admission, sync sharing, and MCP overlay/delivery/components entrypoints.
Caller edits consolidate authority into admission; no parallel compatibility path remains.
MCP names remain; phase/receipt/lease/plan-slot operations disappear with their machinery.

## Required behavior gates before implementation
G1 stale approval and reconcile cannot overwrite a newer generation; G2 changed policy needs review;
G3 code/migrations need consent; following the same origin raises a normal request; G4 uses successful evidence;
G5 remove/reinstall retains data; G6 lost wake/restart/refusal converges; migration scope stays app-local.
Retain install security cases for groups, bindings, requirements, roles, types, command,
application_ref and boot refusal; retain all person/agent behavior tests.
Run bee/progress install, upgrade, back, remove, data retention and restart through public tools.
Removed machinery tests: phases, receipts, leases and plan slots; record exact files upon deletion.

## Decisions (2026-12-16)
G7 is withdrawn as a host guarantee; framework DSL transactions stay as today, without upstream changes.
An author bypassing the DSL can affect only their own app database; test the enforced database scope.
Follow is a boolean and immutable origin; each new version requests approval, without standing authority.
The two-commit approval exception remains generation-fenced until Part 2.
The previous contract's stop is resolved; continue implementation and choose simple details preserving G1-G6.

## Deleted tests of removed machinery
`tests/lua/approvals/lease_flow_test.lua`; under `tests/lua/gov/`: `lease_{grants,model,store}_test.lua`,
`plan_{protocol,store}_test.lua`, `follow_store_test.lua`, `activation_store_test.lua`,
`activation_owner_{test,fixture}.lua`, `activation_{authority,admission,recovery,migration,follow}_cases.lua`,
`activation_{measure,uninstall,drain,worker}_test.lua`, `activation_{fixture,follow_fixture}.lua`,
`uninstall_pin_test.lua`, `admission_generation_migration_test.lua`, `grant_migration_test.lua`,
`candidate_test.lua`, `migration_work_test.lua`, `publication_{profiles,service}_test.lua`,
`publisher_test.lua`, `destination{,_public,_service}_test.lua`, `hub_snapshot_probe.lua`,
`shadow_materializer_probe.lua`, `overlay_resolver_{test,fixture}.lua`, `overlay_{driver,artifact}_cases.lua`,
`hub_resolver_test.lua`, `stored_{capabilities,rules}_recovery_test.lua`, `author_test.lua`,
`binding/_index.yaml`, `binding/application_admissions_dependencies_test.lua`.
