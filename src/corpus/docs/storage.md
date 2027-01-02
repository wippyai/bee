# Node storage

A node keeps its durable state in one SQLite database, the resource `bee:db`
(`kind: db.sql.sqlite` in `src/_index.yaml`, `foreign_keys: true`). Its file is
`.wippy/bee.db` under the node's state directory unless `BEE_DB` names another
path. Registry history is kept apart by the runtime.

## Failure causes

The raw text of an unexpected failure can quote a credential, an environment
value, a command argument or a path. Records carry a fixed reason, and the text
goes to one file of its own, `ring.json` in the folder `BEE_DIAGNOSTICS_ROOT`
names: `diagnostics` in the state directory of the built binary,
`.wippy/diagnostics` otherwise. The volume the store opens,
`bee:diagnostics_files`, is rooted at that folder and reaches nothing else of the
node's state. Boot creates a missing folder; the folder and the file are
readable by their owner alone. The file
holds the newest 256 causes, each cut at 4 KiB on a character boundary, keyed by
the attempt or service that failed, and the mark of what the person has been
shown. It has no change capture, sync export or workspace mount.

`bee.diagnostics:record` is its one writer and runs on a single worker, so writes
never interleave; each write replaces the file in one rename. The file is never
part of boot: a missing file is an empty ring; a file that cannot be read or
decoded makes Recent failures say diagnostics are unavailable until the next
cause replaces it; a folder that cannot be written answers a storage problem and
the node runs on. A file larger than the largest ring the bounds allow (about
6.9 MiB) is not read and counts as one that cannot be decoded.

A link at `ring.json` is never written through: the runtime refuses to publish
over it, so nothing is kept until the link is removed. A link to another file in
the folder is read; one leading out of the folder is not. A link at the folder's
own path is followed like any folder path: the ring is kept in the folder the
link names. A file at the folder's own path is a damaged state folder,
like one at the state path: the runtime refuses the boot and names it.

`bee.diagnostics.service:listener` follows the supervisor and keeps the error of
a service it reports failed, or exited with an error, from the update it
receives, and remembers only a digest of that error. It raises `service.failed`
on `bee.attention`, and waits on events alone. The supervisor holds no error for
a service that ends with an error the runtime treats as final (not retryable),
such as a plain raised error: it reports that service exited, so no cause is kept
and no notice follows. `bee.diagnostics:record` raises `failure.kept` for every
other cause it keeps, such as a failed agent start. The node's own shell shows one
notice for them all until the person opens Recent failures, also when it starts
after the failure.

Text is stored without control sequences, control bytes, invisible formatting
characters or bytes that are no text (each becomes U+FFFD); a cause keeps its
lines. A file a new cause replaces because it cannot be used is logged once, by
a fixed message.

Each entry carries lines Bee writes: a label (the agent driver's title and its
profile and role title, or the service's title) and the fixed reason. The panel
strips what storage strips from everything it draws, and shows every entry's
attempt or service id beside its label.

`bee.diagnostics:record` writes a cause for a caller holding
`bee.diagnostics.record`: the placement processes and functions, the Docker
owner, the Agents app, the retained presentation executor and the service
listener. `bee.diagnostics:recent` answers it to a caller holding
`bee.diagnostics.read`, which of the shell's commands only `bee.shell:main`
holds; `bee client` does not. A package that names either authority, the
Processes service list `bee.apps.processes:services` or its action
`bee.processes.services` is refused at admission. A rule that reaches them
without naming them, by an expression or a wildcard over everything, is broad
authority the person may approve, with the warning below. Bee puts the text in no tool, gateway or MCP reply, sync or hive
message, thread record or session snapshot.

Two limits hold:

- A policy that grants every action on every resource reads and records
  diagnostics. A library the person approves with that authority, for one through
  the group `wippy.security:process`, is such a policy. Its approval card says
  that the package can read the raw text of failures kept on this node, as it
  does for every power asked that reaches the causes.
- The Agents app, its picker and its execution entry run as one process, so on
  this runtime recording authority cannot be narrower than that process.

The person reads it in Recent failures, a window the shell of the node's own
terminal draws itself, opened from its notice, its desktop menu or Processes. A
`bee client` display, on this machine or another, and a shell showing another
node offer none of these. Processes holds `bee.diagnostics.count`, which answers
the number of kept failures and none of their text, and asks the node to open the
window on such a display; the window is not kept across a node or display
restart.

A process running as the same OS user, such as a native agent or Terminal, can
read the file: this boundary does not keep it out. The runtime's supervisor
holds a service's error itself, and a scope granted `system.read` on
`supervisor` reads it there.
## Private folders

The node's private folders are its state directory (the one the Bee executable
runs the node in; `.wippy` below the working folder in a source run), the
database with its journal files and the environment file wherever they lie,
the application databases, the placement root, the provider account homes, and
the machine's Bee configuration: `$XDG_CONFIG_HOME/bee` when set,
`$HOME/.config/bee` and `$HOME/Library/Application Support/bee`
(`bee.node:private_paths`). A node that cannot locate one of them does not
start: HOME must name an absolute folder, and XDG_CONFIG_HOME, when set, too.

A folder is judged by the directory it resolves to, through links and other
spellings. These are refused:

| Where | Refused |
|---|---|
| Workspace added, folder named, folder browsed | a folder that is or lies in a private folder |
| Generated file volume; a Git root or common directory; a preparer's further writable root | also a folder that holds one |
| A package's own `fs.directory`, database file or environment file | a path that reaches one, and a path taken from a variable |
| Generated command folder, source read, working folder of a native agent | a folder that is or lies in one |
| Any other folder of a native attempt (a profile file, a further resource) | also a folder that holds one |
| Container mount | a folder that is or lies in one |

A retained session's home lies in the placement root; an attempt is given the
home of its own session there and nothing else of it.

A container mount that holds a private folder gets an empty read-only folder
over the folder directly below the mount that leads to it, when that folder is
private itself or is named `.bee` or `.wippy`; the container cannot move it,
and inspection requires it. Where a private folder lies under any other folder
of the mount (a project inside the person's own folder structure, HOME), or the
folder to mask does not exist, the launch is refused.

Folders are checked when an application is reviewed, when it is installed,
updated or restored at node start, when the node starts one of its windows, and
when an attempt is admitted. An installed application whose folder has come to
reach a private folder is not started and the refusal names the reason; at node
start it is left out and the Library shows why. A link changed between a check
and the use of the path, also under a window that already runs, is not seen
until the next check. A hard link to a private
file, made by someone who could already read it, is not detected.

A native agent runs as the person's OS user and can read and change these
folders directly: a working folder above them, and the driver's own sandbox,
do not hide them. Container placement is the isolation that does.

## Ownership

Each component owns the tables with its own prefix and no other component
writes them. A shared database does not share table authority.

| Component | Tables |
|---|---|
| `bee.node` | `bee_node_*` (workspaces, folders, desktops, instances, settings, test runs) |
| `bee.threads` | `bee_thread_*`, `bee_sessions`, `bee_session_*` |
| `bee.approvals` | `bee_approval_*` |
| `bee.gov` | `gov_*` |
| `bee.gateway` | `bee_gateway_*` |
| `bee.credentials` | `bee_secret_*`, `bee_configuration_*` |
| `bee.placement.native` | `bee_attempts`, `bee_attempt_texts`, `bee_placement_*` |
| `bee.hive` | `bee_hive_*` |
| `bee.sync` | `bee_sync_*` |

Aggregates and caches are projections an owner can rebuild.

## Schema

Each component's `migrations` namespace holds one baseline: the `schema` library
with the statements and table names, and one migration that creates them.

```yaml
- name: node
  kind: function.lua
  meta:
    type: migration
    target_db: bee:db
    timestamp: '2026-10-03T00:00:00Z'
  source: file://node.lua
  method: run
  imports:
    migration: wippy.migration:migration
    schema: bee.node.migrations:schema
- name: schema
  kind: library.lua
  source: file://schema.lua
```

`bee.deps:migration` depends on `wippy/migration` with `app_db = bee:db`; it
applies every pending migration that targets `bee:db` at boot, in `timestamp`
order, and records each in its ledger. The baseline creates its tables on a
fresh database and refuses one that already holds any of them, leaving it
untouched. A schema change edits the baseline and raises the state format
revision, and `bee.persist:state_guard` then refuses a database of an earlier
revision: a person starts fresh with a new state folder.

## Access

`bee.persist:database` opens the node database (`open()` returns a `sql.DB`
for `bee:db`) and `bee.persist:transaction` runs write and read transactions
over it. SQLite serializes writers on the resource's single connection; a busy
database fails the write with `BUSY` after rollback.

Access is a security grant: an actor needs `db.get` on `bee:db`. An application's scope
holds no grant on the node database beyond what its admission names, so it
does not open it. It reads and writes through an owner's contract, or through an isolated
database granted by the `app.database` capability.

`bee:changes` (`db.cdc.sqlite`) streams inserts, updates and deletes of the
node database; a subscriber names the tables it follows (`bee.threads.service`
follows `bee_thread_records`).

## Workspace folders

`bee.env:workspace_root` is the folder the node runs in. The node's workspace
rows, desktops and kept app instances live in `bee.node.persist:workspaces`; see
`docs/workspace_catalog` and `docs/workspace_state`.
