# Overlay authoring, admission and installation

Governance owns what other people's content may do on this bee: agents author
overlays, one admission judges every artifact, a person approves the exact review,
and the install owner carries the approval out. The component is one namespace,
`bee.gov`, with `bee.gov.service` for its processes and `bee.gov.traits` for the
agent tools. Metadata describes; only host-selected permissions authorize.

| File | Owns |
| --- | --- |
| `artifact.lua` | The immutable artifact: canonical entry bytes, their SHA-256 and the origin (node, component, version, maker) |
| `author.lua` | Overlay staging, frozen snapshots and bounded workspace source reads |
| `entry_facts.lua`, `admission.lua` | What each entry declares, and the one judgement over it: a `Review` or a `Refusal` |
| `driver_access.lua` | The bindings, login formats and home folder reads of a driver's entries |
| `kernel_manifest.lua` | The protected kernel built from the live registry |
| `capabilities.lua` | Application capabilities: requests, grant records, generated resources and the runtime gateway |
| `approval.lua` | The question a person answers and what the answer writes |
| `install.lua` | The install operations and the public facades |
| `reconcile.lua` | One slot brought to what its row asks for, boot recovery, following and the worker |
| `materialize.lua`, `migrate.lua` | The registry overlay of a slot, and an application's own migrations |
| `store.lua`, `migrations/` | The slot leases, and the baseline schema of the tables in the node database |
| `share.lua` | Versions shared across the hive over Sync |
| `super_edit.lua` | Edit mode for the parts of Bee the host opens |

## Authoring

`bee.gov:overlay_call`, also the binding of `bee.gov:overlay_contract`, is private
authoring and installs nothing. Operations are `guide`, `source`, `create`, `list`,
`read`, `put`, `append`, `remove` and `freeze`. An overlay belongs to the authenticated
workspace, or to the caller itself when it has none; a request never names an owner.
Reading needs `bee.gov.overlay.read`, changing `bee.gov.overlay.write` and reading
workspace source `bee.gov.overlay.source`.

Create uses expected revision zero; every other change carries the revision `list`
returned and an `idempotency_key`. Repeating a key with the same request returns the
first receipt, and with another request conflicts. `put` replaces one file from
`content` or canonical `content_base64`; `append` needs the current byte `offset`, and
`result_digest` asserts the assembled file. An overlay holds at most 256 files, 240-byte
paths, 4 MiB a file and 16 MiB in all, and a read returns at most 16,384 bytes with
`offset` and `eof`. `freeze` stores the measured file set under its digest without
changing the revision; later edits do not change it.

`entries.json` in the frozen overlay is a plain JSON list of complete registry entries.
The artifact is built from it, holds at most 512 entries and 262,144 canonical bytes,
and is measured over those bytes alone, so its origin never changes its digest. `maker`
in the origin is the name a person knows the author by: the name a paired client gave
or the label of an agent session, which the gateway puts on the authenticated actor. It
is empty when the caller has none; an identifier is never stored as a name.

`source` reads a bounded window of a file in the authenticated workspace folder. Hidden
and credential paths are refused.

## Admission

`admission.admission(artifact, profile)` is the only place that decides what content
may contain, from every source: an agent's delivery, another machine's version, a Hub
application, a Hub library and the next boot. It reads each entry once into facts and
enforces every rule over them. A refusal names a code, the entry, the reason and a remedy.

`bee.gov:activation_profiles` holds the host's ceilings; remote content cannot edit it.

- `workspace_applications`: one `process.lua` application in the namespace
  `app.<overlay>` and its children. Runtime modules outside the list are admitted only
  by a capability whose catalog template names them.
- `workspace_drivers`: a `driver.<name>` overlay that owns `bee.driver.<name>` and the
  child namespaces the host names, from this node only.
- `libraries`: Hub packages without an application, judged through
  `admission.libraries`, which admits each package a plan adds or updates as its own
  owner beside what stays installed. A library may ask for broad authority, such as a
  service that starts by itself, a runtime module of the `broad` list or a policy wider
  than its own entries. The review lists each power of each entry and the person approves
  that list, worded by `bee.approvals.types:broad` on every surface: grouped by what it
  lets the library do, most powerful first, with the entries in Details. The Hub then starts, restarts and stops exactly those services
  (`component/hub`).

Content never names a host identity, joins another owner's policy group, takes a held
credential or driver identity, targets another package's entries or changes the
protected kernel. The kernel is built at decision time from `bee.kernel` declarations and
everything they depend on.

The `Review` names the slot, artifact digest, origin, policies, bindings, databases,
folders, migrations, capabilities, services that start and broad statements. Its
canonical digest is what the person approves.

## Installing

A slot is a workspace and a name: an application overlay, `driver.<name>` or
`hub:<owner>/<name>`. Its `gov_install` row holds the wanted, applied and previous
artifact with their reviews, the approval, the last problem and a generation. Each
change names the generation it saw, and a slot lease with a rising fence serializes
processes; an effect proves its lease, generation and digest first.

- `bee.gov:delivery_call`: an agent's `preflight`, `request` and `status`, and `publish`
  to share an installed version. `request` admits the frozen snapshot and asks the
  person. It installs nothing.
- `bee.gov:destination_call`: the Library's `available`, `list`, `get`, `status`,
  `preview_hub`, `install`, `install_hub`, `remove`, `back`, `recover` and `follow`. The
  facade authorizes the caller for the workspace and enters the install owner's own scope.

`approval.propose` files one request for the exact review at the next generation. The
answer runs inside the decision's transaction: an approval authorizes that generation
and review, and any other ending returns the slot to what is installed. The decision wakes the
activation worker, which reconciles the slot: it admits the artifact again, provides the
application's databases, runs pending migrations, writes the overlay and records what
is applied. A failure leaves the problem on the row and the slot reads "left out".

`remove` clears the overlay and keeps the databases and the previous version. `back`
returns to the previous version; it is refused when a later version ran a migration the
earlier one does not hold, and asks the person when the earlier version may do more.
`bee gov revert <workspace>/<slot>` does the same without a display. `follow` asks for
approval of each newer version from the same bee and component.

Overlays live in the process, not in registry history. At boot the recovery service
clears abandoned leases, provides the databases of every slot and reconciles every slot
that should be installed; content that is refused stays out and the row says why.

## Capabilities, databases and migrations

An application asks in `meta.application.capabilities`; the capability catalog words each
request and `capabilities.lua` turns an approved one into host entries: a dedicated
SQLite database, a workspace folder, an executor fixed to one command and folder, or a
policy. `bee.gov:contract_call` and `bee.gov:http_request` check the caller's own live
grant record for each call, and `bee.gov:granted_resources` returns the caller's
databases, folders and executors by their logical names.

Migrations target only the application's own database by its logical name. They run
from staged entries in a scope that reaches that database and nothing else. The body
each migration ran with is recorded, and a later version must keep it unchanged.

A library never migrates or opens Bee's database or another package's. A requirement that
names the database of its migrations or of a `store.sql` takes, when given no value, one
SQLite database of that library alone, by the same identity and location as an
application's (`admission.library_database`); any other database is refused. The Hub asks
`bee.gov:library_data`, which only its own scope may call, to provide it and to run the
library's migrations there from staged entries before the library is installed: a
migration that fails installs nothing. The database is an installed entry, so the
library's entries may depend on it when the node starts, and it stays after removal.

## Sharing

`share.lua` publishes an installed version on the Sync feed
`governance.application_versions`. A peer reads and verifies the bytes from its own
replica and judges them under its own profiles. Sharing carries no decision.

## Edit mode

`bee.gov:protected_kernel` lists the entries of Bee the host opens. Settings is the only
caller of `bee.gov:super_edit_call`: the person names an area and a duration of at most 24
hours, and the host adds one expiring profile per namespace. An overlay may then replace
durable entries of exactly those namespaces, with the original ownership kept in the
review. It starts nothing by itself. Turning Edit mode off, or a failed local
start, removes the profiles and their overlays, and Bee's own entries return.
