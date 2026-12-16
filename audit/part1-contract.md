# Part 1 contract — blocked before implementation

Branch: `refactor-installs`. Baseline: gov 22,005; whole src 145,712 Lua+YAML lines.
This is a proposed public contract, not an implemented API. G7 blocks acceptance below.
The requested external copy is `bee-notes/os-design/part1-contract.md`.
Old alpha installation history and separate lease machinery disappear; application data stays.

## Owners and public records
Names below are module exports; consumers import them, never redeclare their shapes.
`Id`, `Digest`, `Bytes` are validated strings; `Generation` is a nonnegative safe integer.
Serialized bytes are decoded only at artifact/storage/transport boundaries.
No public/internal record uses `Object`, `any`, or `unknown`.

`artifact.lua` owns:
```text
Origin = {node: Id, component: string, version: string, maker: string}
Artifact = {digest: Digest, bytes: Bytes, title: string, origin: Origin}
```
Artifact bytes contain the immutable package, including exact dependency versions and sources.
The decoded registry-entry union remains to be specified before this contract is accepted;
existing `inspection.Entry` and governance Object aliases do not satisfy the type requirement.

`admission.lua` owns:
```text
Refusal = {code: string, target: Id?, message: string, remedy: string}
Slot = {workspace: Id, name: Id}
Database = {name: string, id: Id, kind: "sqlite"|"postgres"|"mysql", prefix: string?}
Policy = {id: Id, canonical_body: Bytes}
Binding = {entry: Id, contract: Id, methods: {string}, policies: {Id}}
Requirement = {id: Id, entry: Id, path: string, canonical_value: Bytes}
Migration = {id: Id, database: Id, ordinal: integer, source: Bytes, dependencies: {Id}}
Dependency = {id: Id, canonical_entry: Bytes}
Folder = {id: Id, root: string, subpath: string, access: "read"|"write"}
Profile = {id: Id, slot: Slot, owner: Id, kinds: {string}, modules: {string},
  types: {string}, names: {Id}, policies: {Policy}, databases: {Database}, folders: {Folder}}
Follow = {node: Id, component: string, code: boolean, migration_classes: {string},
  until_ms: integer?, approval_id: Id}
Review = {version: integer, slot: Slot, owner: Id, artifact: Digest, title: string,
  origin: artifact.Origin, profile: Id, policies: {Policy}, bindings: {Binding},
  requirements: {Requirement}, databases: {Database}, folders: {Folder},
  migrations: {Migration}, dependencies: {Dependency}, generated_entries: {Dependency},
  applications: {Id}, drivers: {Id}, roles: {Id}, commands: {string}, follow: Follow?}
```
Canonical policy/value/entry bytes require one schema-specific decoder at admission.
This representation is provisional until the entry union resolves the typed interior requirement.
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
  applied_review: admission.Review?, problem: admission.Refusal?, follow: admission.Follow?}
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
problem TEXT NULL, follow TEXT NULL, PRIMARY KEY(workspace,slot))` stores current intent.
JSON columns decode into the owner records above. Digests reference artifact rows.
Removal retains a generation tombstone, stable database identity and successful-version evidence.
`database(workspace,slot,name,id,kind,prefix)` outlives removal; each target DB owns its ledger.
One baseline schema refuses older governance databases with a start-fresh message.
Choosing an older version never runs down migrations or erases application data.
G4 needs an explicit successful-version predecessor for back after a successful upgrade;
one applied_digest alone only supports back from an unapplied wanted version. Resolve before code.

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
Migration execution requires G7's host-owned transaction; auto-start plus migrations stays refused.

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
Caller line budgets and the complete entry union remain unfinalized; no reduction is claimed.
MCP names/inputs: no changes made or approved by this draft.

## Required behavior gates before implementation
G1 stale approval and reconcile cannot overwrite a newer generation; G2 changed policy needs review;
G3 code/migrations need consent or matching standing authority; G4 back uses successful evidence;
G5 remove/reinstall retains data; G6 lost wake/restart/refusal converges; G7 data+ledger roll back together.
Retain install security cases for groups, bindings, requirements, roles, types, command,
application_ref and boot refusal; retain all person/agent behavior tests.
Run bee/progress install, upgrade, back, remove, data retention and restart through public tools.
Removed tests: none. New tests: none; design stops before fixture/regression work under CLAUDE.md.

## Stop: G7 transaction ownership
Root cause: artifact-controlled migration functions own database transaction completion;
the host accepts a result after execution instead of owning the data-and-ledger boundary.
`src/hub/binding/migration_runner.lua:204-226` calls an arbitrary migration function with IDs,
accepts standalone results, and has no enclosing target-database transaction.
Pinned wippy/migration 0.3.21 gives impl.up/impl.after the full transaction, then writes the
ledger and commits (registry source lines 134,164-169,183,196); ordinary DSL use is atomic,
but the callable contract does not enforce G7 for every admitted artifact.
The pack SHA256 is 215445ba5e9c79a36af1dcf59277946c8b7a7f20d372a296f295fa99ddc4b430.
The existing app_database_test.lua:377-420 also preserves callable Lua migrations with modules.
Admission cannot establish arbitrary Lua's transaction behavior by inspecting its source.
Required resolution: a host-owned migration execution API with scoped statement access,
host-only completion/ledger authority, and enforced exclusion of independent writes/effects;
or an explicitly changed migration authoring contract. Source-text checks are insufficient.
An upstream migration/runtime change is outside this worktree's src/gov-and-callers scope.
No source moves, adapters, migrations, fixture edits or test deletions occur while this is open.
Validation: documentation whitespace/150-line limit only; runtime suites, lint, boot-check
and agent-corpus-local are not run because implementation stops at the design gate.
Lines after: gov 22,005; whole src 145,712 Lua+YAML. No implementation reduction.
Missing: finalized contract/types/caller budgets, G1-G7 tests, implementation, caller moves and validation.
