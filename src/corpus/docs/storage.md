# Node storage

A node keeps its durable state in one SQLite database, the resource `bee:db`
(`kind: db.sql.sqlite` in `src/_index.yaml`, `foreign_keys: true`). Its file is
`.wippy/bee.db` under the node's state directory unless `BEE_DB` names another
path. Registry history is kept apart by the runtime.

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
