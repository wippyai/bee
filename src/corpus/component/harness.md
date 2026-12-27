# bee.harness

The harness owns host-selected CLI definitions, launch admission, window
presentation and process preparation. `component/sessions` owns the durable
session contracts and the public catalog; Threads owns the durable records.
Driver packages own provider arguments, codecs and readiness descriptors.

## Namespaces

| Namespace | Responsibility |
|---|---|
| `bee.harness` | `types` and the `profiles` contract |
| `bee.harness.catalog` | Reads one registry snapshot, classifies driver bindings (`meta.type: harness.driver`) as compatible or not, and marks them activated only when `bee.harness.launch:harness_activation` names them. Compatibility and activation describe capabilities; neither authorizes a launch |
| `bee.harness.launch` | Decodes `bee.launch_definition` entries, measures admission plans, admits the authenticated caller, names the workspace folders and credentials a start needs (`setup`), resolves framework agents (`agent_resolver`), and measures readiness (`locate`, `readiness`, `probe_cache`). The `locate_probe` function measures activated drivers for the Sessions catalog; it reads login-file existence only. Entries `harness_activation` (the activated driver bindings) and `harness_setup` (first-use roots and credentials keyed by definition-declared resource names) |
| `bee.harness.carrier` | Runs one admitted attempt as a machine over injected IO: checkpoint, hooks, hook records, delivery, interrupted-attempt recovery, settlement of the thread receipt through the typed driver and placement contracts |
| `bee.harness.permission` | Decodes permission requests and runs the shared durable approval exchange for carriers and interactive hooks; driver descriptors declare answer transports |
| `bee.harness.binding` | Functions `call` (the profiles facade), `capabilities`, `resolve`, `admit`, `start`, `locate_probe`, `present`, `present_restore`, `present_type`, `present_activity`; the `profiles_local` binding of `bee.harness:profiles`; `windows`, the window constructor for each admitted placement binding |
| `bee.harness.profiles` | The typed saved-profile protocol (`bee.agent-profile@3`) |
| `bee.harness.profiles.binding`, `.persist` | Profile validation against pinned driver definitions and descriptors, and the Sync profile feed with CAS revisions, tombstones and receipt replay |
| `bee.harness.service` | `presentation_service` supervises window owner and executor processes; `presentation` exposes the `open`, `restore`, `type`, `activity` functions through which Agents drives a window; `carrier` process; `session_idle_stop` |
| `bee.harness.api` | HTTP endpoints for gateway hooks: `POST /hook/:action`, `GET /hook/:action/:event`, `POST /hook/:action/mcp` |
| `bee.harness.app` | The Agents application (`bee.harness.app:app`, command `agent`) |

Driver metadata and registry entries never select an executable path, login
source, placement grant or permission policy. Launch admission pins the
definition, driver binding, driver profile, policy and placement plan. The
Agents app and the `bee claude`, `bee codex`, `bee agy`, `bee grok`,
`bee muse` and `bee opencode` commands (`bee.app_command` entries naming
`bee.harness.app:app` with the driver's `default_window` profile) pass the selected
definition back through admission before execution.

`bee.harness.service:presentation_service` runs on the workers host after Bootloader
and Threads, with a ten-attempt restart budget. The trusted presentation functions
send admitted opens and restores to that service using a launch registration that
viewer permissions cannot create. The service keeps each window's principal,
workspace and trait ceiling and monitors its linked owner; each owner links its
executor. A service failure stops those children and releases their live aliases.
The next open or restore reads the existing Threads continuation and restores the
session under the same principal. Session IDs, operation keys and durable thread
records survive the process failure; terminal contents belong to the stopped
processes.

`BEE_SESSION_IDLE_STOP` (default `24h`) is how long an agent nobody uses keeps
running after its last turn ended with nothing waiting; empty keeps agents running
until their session closes.

## Session catalog and readiness

The new-session picker calls `bee.threads.sessions:catalog.list`. The Sessions owner
lists registered definitions and saved profiles, checks each route with launch
admission, then asks the host locator to measure the driver's executable,
version, platform and login-file presence. Ready entries appear by default;
`include_unavailable` adds entries that need attention with their reason. The
locator never reads login contents, and catalog results grant no launch
authority. Opening a session performs admission again under the caller's
host-selected policy.

## All-allowed profiles

In Profiles, choose Local or Docker, expand Advanced, and save the driver's
permission selection below as the person. The profile and permission review
show **All allowed** and identify the placement. These choices never become
implicit host defaults. Agents and delegated callers cannot create consent;
using an existing person-approved profile preserves its recorded authority.
Host option constraints, Bee tool grants, explicit provider denies, and Docker
mount/network isolation still apply.

| Driver | Saved option | Native CLI control |
| --- | --- | --- |
| Claude | `permission_mode=bypassPermissions` or `permission_bypass=true` | `--permission-mode bypassPermissions` or `--dangerously-skip-permissions` |
| Codex | `dangerously_bypass_approvals_and_sandbox=true` | `--dangerously-bypass-approvals-and-sandbox` |
| Codex | `sandbox=danger-full-access`, `approval_policy=never` | `--sandbox danger-full-access -c 'approval_policy="never"'` |
| Agy | `dangerously_skip_permissions=true`, `sandbox=false` | `--dangerously-skip-permissions` without `--sandbox` |
| Grok | `permission_mode=bypassPermissions` | `--permission-mode bypassPermissions` |
| Muse | `yolo=true` | `--yolo` (also trusts this workspace for the run) |
| OpenCode | `auto=true` | `--auto` (auto-approves except explicit denies) |
| Wippy | No CLI permission option | In-process driver; placement launches, including Docker, are unsupported |

Claude's `dontAsk` denies unapproved tools; it is not an all-allowed mode.
`allow_permission_bypass=true` enables Claude's bypass switch without selecting
it. Muse's `approval_mode=never` suppresses approval prompts but does not disable
its sandbox. The full-permission controls above are available in both supplied
placement profiles; a custom placement must declare its own option ceilings.
CLI help evidence and supported versions live in `tests/fixtures/driver-options`.

## Saved profiles

Saved profiles use `bee.agent-profile@3`, stored in the Sync feed
`harness.profiles:<workspace digest>` with `harness.profile.changed` events.

- Identity: `schema_revision`, `definition_ref`, `driver_binding_ref`, `name`; optional `agent_ref`, `owner_component_revision`, `spec_digest`. Revisions stay in the CAS store envelope.
- `provider`: `{schema_ref, schema_revision, values}`. Values use descriptor option IDs. Named fields and `options` flatten into that map; unknown or invalid values retain their source in a repair diagnostic. Role, context and traits remain profile fields.
- `bee`: scoped `mcp`, `files`, `workspaces`, `credential_refs`, `approval_leases`, `permission_answers`. References describe requested authority and never grant it.
- `placement`: `{kind="native", home="private"|"machine"}` or `{kind="docker", profile_ref, overrides?}`; optional `workdir` and `thread`. Every session runs in an interactive window, so a profile names no presentation, budgets or supervision.

Copying a profile transfers no authority; machine home requires host
permission. The gateway checks saved MCP scopes against every decoded call.
`bee.driver.cli-descriptor@4` declares each configurable field's canonical path,
ID, value schema, label, description, group, security class, defaults, contexts,
support evidence and mappings. `bee.drivers.descriptor:effective` compiles these
with installed capabilities and host constraints for the editor, admission and
rendering. Rights narrow by subsets, denies combine by union, limits take minima,
and permission modes compare declared capabilities. Person-only values require
a person write; consent never raises host ceilings. The catalog accepts `definition_ref`, `query`
and `sort` (`name` or `driver`). A saved profile that no longer validates keeps
its source and CAS revision in a JSON repair form and blocks launch until
repaired. A stored profile in another schema revision is refused: the reply
names both revisions, nothing overwrites it, and the person removes it and
creates it again. Docker overrides narrow memory,
CPU, pids and admitted mounts, or keep the pinned image and non-root user.

## Agents application

Open **Start > Agents**. The window title is **Agents**; its views are
**Sessions** and **Profiles** (agent profiles). **Start agent** opens Profiles
to choose a profile and launch its agent.

The Sessions list shows each session's title, state (idle, working, stalled,
needs you, stopped, closing, closed) and last reply. Enter opens a session's live
terminal, N starts an agent through Profiles, P opens Profiles, X closes a session, W toggles current
workspace or all, C shows closed sessions, R refreshes. The picker has search (`/`),
unavailable entries (U), setup (S), sort (Ctrl+S), edit or customize copy (E) and
new profile (N). Esc goes back. Closing the window leaves its sessions running
and addressable; each Agents window is a separate application instance.
D in Sessions (Ctrl+R in an open session) removes a session after a confirmation: its agent is
stopped first and the agent CLI's own files stay; Enter keeps its thread history, H removes it too
unless the thread is shared with other sessions, apps or peers.
E in Sessions (Ctrl+E in an open session) renames a session; an empty name returns its automatic title.

The profile editor has Basic and Advanced fields (Ctrl+P), saves with Ctrl+S under
the existing profile revision and operation keys, and shows Revoke Docker access
(Ctrl+R) for Docker profiles. Saving grants no new authority.

Docker profiles with host-selected environment provisioning can be ready before
the network exists; admission then requests the person approval described in
`component/placement:docker`. Starting a new session from a closed one
reuses its saved profile ID and revision; a changed or removed profile refuses the
session instead of falling back to defaults.
