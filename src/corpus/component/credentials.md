# bee.credentials

The owner-local credential broker. A workspace names its credentials; each name
has one source the host admits (`bee.credentials.env:credential_sources`: an
`env.variable` entry or a login folder, the workspace or `*`, the audience or
`*`, a provider, the forms allowed). The row keeps the source, its revision and
a digest of everything the host says of it - format, destination, paths, setup
and write-back - and never a value. A value the person enters is kept apart,
sealed by the node encryption key.

A start calls `select` for each credential its launch names, in the requester's
own authority, and records what it returns in the attempt: the name, the
revision, the source and where the value goes. That record is all an attempt has
of a credential. There is no lease to renew and no receipt to revoke.

One check serves every use: the name still has the revision the attempt was
given, and the host still says the same of the source. `select` makes it at the
start, `check` when placement starts the attempt and while it supervises it,
`materialize` when the value is delivered and `write_back` when a refreshed
login returns. `materialize` answers only for an attempt that is starting and
only for a credential its record names. The value is read then, so a rotation at
an unchanged source reaches the next start. A value that an environment cannot
carry (NUL, line breaks, over 8 KiB) is refused without being echoed.

Replacing a source with `define` names the revision it replaces in
`expected_revision`. An entered value belongs to the workspace it was entered in.
Replacing a source, or changing or clearing an entered value,
marks every attempt that was given it in the same transaction: one that runs is
told to stop, one that has not started ends. Its record says
`credential.replaced` and tells the person to start the agent again; the next
start uses the new source. A value already inside a running child cannot be
scrubbed, so the child is stopped. A host that withdraws or changes a source is
found by the next check.

An `optional` credential without a value is delivered as absent. Missing
required sources, permission failures, invalid JSON and other source failures
remain errors. A login file is opened directly and only a `NOT_FOUND` open error
counts as absence: an unreadable file refuses an optional credential too.

The host's `data.formats` map selects reviewed component-owned registry entries
whose data declares an environment destination or a relative login layout.
Claude declares a subscription token destination and a JSON login file.
Codex declares an API-key destination and a JSON login file. Agy declares an
opaque file. File sources name a host-selected `fs.directory`
using `source.kind: fs_directory`. The host source row selects the source path;
when omitted, it uses the declared login basename.
`data.declared` names, by exact id, the entries that carry their own source
declaration in `meta.credential`; an entry nobody lists there is no source.
Callers cannot choose a path, filename or mount. A file source may also carry one
host-selected setup declaration: `setup_path`, an optional retained
`setup_destination`, and `setup_content_format` (`json` or `opaque`). The
`setup_initialize_empty` flag admits an empty opaque base only where the driver
composes generated configuration into that file. Ordinary optional settings
files stay absent when their source file is missing. `write_back: true`
separately admits the broker to return a changed login file to that exact
source path; read access alone never grants this capability. A source may also
list exact-path rules in `auxiliary_files` using a source prefix, destination
prefix, suffix and content format. A private driver may request an individual
file matching such a rule; the broker reads only that path and includes it in
the transient home format. Each driver request marks the file optional or
required: an absent optional file is omitted, while an absent selected Codex
named profile refuses the launch. These rules cover named-profile files such
as `.codex/fixture-profile.config.toml`; they do not scan the source tree.
Materialization reads that optional path from the same source. JSON setup is
bounded to 4 KiB; opaque setup is bounded to 64 KiB. It appends the bytes to the
transient returned format as an initializer that may be installed even when an
optional login is absent. The setup declaration and its contents are never
stored, and a missing setup file is allowed. The
host's `bee.credentials.security:credential_file_policy` grants filesystem
access separately from source metadata for selection and bounded
materialization reads. Only the `write_back` binding receives the separate
`credential_file_write_policy`. Write-back compares the source and replaces it
atomically in one step: it needs the credential the attempt was given to still
hold, and the login file to still have the digest that was delivered. A newer
source login causes a conflict and remains untouched. Configuration and state
files are never written back.
Registry source metadata in `bee.credentials.env:credential_sources` alone cannot grant filesystem
read: if a source ref is admitted by metadata but absent from
`bee.credentials.security:credential_file_policy`, selection and materialization fail closed
(`UNAVAILABLE`). Adding another source requires an explicit host policy grant
naming the login root.

Ordinary callers cannot read login files or invoke `check`, `materialize` or
`write_back`. What they can call (`define`, `set_value`, `select`, `list`,
`capabilities`) and every refusal carry only names, digests and whether a value
is there. Only the placement that runs an attempt, holding
`bee.credentials.security:credential_materialize_policy`, receives bytes, while
that attempt starts, in a reply that nothing persists.

Login file reads stop after 64 KiB plus one byte; supplemental JSON and opaque
setup reads stop after 4 KiB and 64 KiB plus one byte respectively. Login and
present setup files reject empty or oversized content. An explicitly admitted
empty opaque composition base is the only exception.
JSON formats additionally require a JSON object or array; opaque formats preserve
arbitrary bytes. The broker never searches or exports the OS keyring: when
credentials exist only there, a login file is unavailable. Provider-specific
JSON fields are opaque.

The pure `formats` decoder bounds paths, environment names and initialization
files, rejecting traversal, sparse arrays, duplicate files and file/directory
collisions. Native placement admits only the broker's frozen format and refuses
its reserved identity-marker path. The component owns its layout; callers still
select a credential name and never supply a materialization path.

Built-in private batch routes use the following home-relative files from the
machine home. Placement projects only these admitted files into a fresh attempt
home; it never walks or exposes the rest of the user's home. Bee's generated
provider configuration is composed separately by the selected driver.

| Provider | Login file | Ambient configuration |
|---|---|---|
| Claude Code | `.claude/.credentials.json` | `.claude/settings.json` |
| Codex | `.codex/auth.json` | `.codex/config.toml`; one selected `.codex/<name>.config.toml` when a named profile is used |
| Agy | `.gemini/antigravity-cli/antigravity-oauth-token` | `.gemini/antigravity-cli/cache/onboarding.json` |
| Grok | `.grok/auth.json` | `.grok/config.toml` |
| Muse | `.config/muse/auth.json` | `.config/muse/settings.json` |
| OpenCode | `.local/share/opencode/auth.json` | `.config/opencode/opencode.json` |

The host source allowlist admits token write-back for these login files only.
When a child refreshes its login, the runner returns the changed file after
exit; the broker requires the credential the attempt was given and an
unchanged original source digest. Codex private routes preserve
`--profile NAME` by projecting only `.codex/NAME.config.toml` through its
host-admitted auxiliary-file rule.

Native placement accepts a login file only with a selected retained session
home or a driver's declared private attempt home. A retained home stays bound to
the login it was signed in from - workspace, name, source and whether it is
optional - and keeps the bytes its provider refreshed; naming the same source
again leaves it usable, another source needs a new session. Attempt homes are
disposable and return token changes through write-back. A partial retained seed
refuses reuse. See component/placement:native for the delivery and filesystem
guarantees.

First-use harness setup can create definition-declared credential names from
host-selected source configuration, without reading the secret. Built-in batch
definitions for all six providers select optional login files under the host's
existing home directory. An absent login leaves the private destination empty
and the window keeps its existence-only login hint; host credential directories
are never created. Agy may import its onboarding JSON, and Grok may import only
`.grok/config.toml` into retained `.grok/.bee-global-config.toml`. Placement
structurally inserts Bee's scoped MCP subtree into the private
`.grok/config.toml`; it never writes the machine or project trees. The host allowlist owns the relative source path; callers cannot supply
it. `define` with `keep` serves this setup: a name that already has the source
stays as it is, one whose host declaration changed is measured again, and one
with another source is refused.

| Namespace | Responsibility |
|---|---|
| `bee.credentials` | Credential contract (`define`, `select`, `check`, `materialize`, `write_back`, `configuration_setup`, `list`) and what an attempt records of a credential |
| `bee.credentials.binding` | Broker authorization, source admission, delivery and write-back; the local contract binding is `bee.credentials.binding:local` |
| `bee.credentials.persist` | SQL repository opened through `bee.persist`: `bee_secret_sources`, `bee_secret_values` and admitted configuration files |
| `bee.credentials.env` | Linked host-selected source allowlist |
| `bee.credentials.migrations` | `schema`: the credential tables; `credentials`: the baseline migration |
| `bee.credentials.security` | Credential policy entries selected by the host |

Actions: `bee.credentials.manage` (define, set_value, list;
`bee.credentials.security:credential_manage_policy`), `bee.credentials.issue` (select for one's own start;
`bee.credentials.security:credential_issue_policy`, only in the workspace the caller's host-issued
identity is bound to through `actor.meta.workspace_id`),
`bee.credentials.materialize` (check and materialize;
`bee.credentials.security:credential_materialize_policy`, attached to node-level placement service
and runner entries, which serve every workspace; an application that runs its
own placement holds `bee.credentials.security:credential_materialize_workspace_policy`, limited to
its bound workspace), and `bee.credentials.write_back` (runner-only return of
an admitted provider login file through the same materialization policy).

OpenCode declares `.config/opencode/provider.key` as an optional auxiliary file
under the host-admitted OpenCode `.key` rule. An `apiKey` value in the global
`opencode.json` can reference it as `{file:~/.config/opencode/provider.key}`.
Create the file only when that provider configuration needs a file-based key;
Bee does not create it or choose its contents. The broker projects that exact
requested file without interpreting its bytes or writing it back. Placement
rewrites a configuration reference only when this file is materialized; a
configuration naming a missing or undeclared dependency refuses before start.

## Machine login links

Bee selects `link_policy: owner_safe` only on `bee.env:machine_login_source`.
The broker's checks and reads use that directory;
there is no separate absolute-path credential reader. On Unix, external symlink
chains have a 40-link limit and loop detection. The canonical target must be a
regular file. Its owner and every canonical parent's owner through filesystem
root must be the process UID or root, and every mode must satisfy `mode & 022 == 0`.
Sticky directories have no exemption. This uses the owner/mode rule from
[OpenSSH `misc.c` `safe_path`](https://github.com/openssh/openssh-portable/blob/master/misc.c).

Runtime refusals name the path and cause, and a refused start keeps that
reason. Selecting a credential checks presence only, without opening login
contents.
Writes, creates, renames and deletes retain root containment.

Configuration admission is a set of rows keyed by workspace, provider and base
path. The person's decision writes the admission in its own transaction, so an
approved configuration is admitted as soon as the decision commits.
