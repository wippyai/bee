# bee.placement

The placement contract and its values. A placement runs one admitted launch
as one attempt: it validates an owner's admitted request, records intent
before anything external exists, starts the child inside a runner it owns,
proves every transition with evidence, and removes the attempt's private
home only after the process is proven gone. Placement implementations own
executors, directories and receipts; this contract module owns none of them.

| Namespace | Responsibility |
|---|---|
| `bee.placement` | `types`: spec, grant, attempt, evidence and capability values; `spec`: the digest and stored form of a spec; `transitions`: the execution and cleanup state machines and who may move them; `decode`: decoders for values that cross an owner boundary; contracts `placement` and `workdir_preparer` |
| `bee.placement.binding` | `resolver`: measures one selected placement contract binding and its exact method targets from a caller-owned registry snapshot |
| `bee.placement.profiles` | `profiles`: `bee.placement_profile` entry decoding and the default `bee.placement.profiles:native`; `paths`: physical directory resolution and write-root containment |

The host resolves one `bee.placement:placement` contract binding from the
registry snapshot used for launch admission. Its digest and method targets
travel in the attempt's spec, and the carrier records the binding ID in
`attempt.prepared`. The native implementation records no spec naming another
binding; native windows require the exact native binding ID.

`bee.placement_profile` entries use `schema_revision: bee.placement-profile@1`
and name a `placement_binding`. The native default selects
`bee.placement.native.binding:binding`. Docker profiles select a digest-pinned
image, non-root uid:gid, host-selected network, bounded memory/CPU/PID limits,
resource mount destinations and an interactive executor route. Registry metadata
describes the placement; the launch policy's `placement_profiles` allowlist and
resource grants authorize its use. Saved agent profiles carry only the selected
reference. Launch requests pin both its reference and digest.

Placement implementations also discover and invoke host-authorized
`bee.placement:workdir_preparer` contract bindings (`plan`, `setup`, and `cleanup`).
A preparer contributes extra writable roots inside already write-granted roots,
persists read-only plan state before setup starts, and cleans up when the attempt ends.
Failures are recorded as placement evidence.

## Rules

- One attempt is one row of `bee_attempts`, which holds its state: execution,
  cleanup, the carrier epoch and the thread records it started from. What it
  runs and its carrier's checkpoint are rows of `bee_attempt_texts`, so a change
  of state stays small. `bee.harness.launch:start` writes it once with the `Spec` (`placement/types.lua`) it runs:
  the owner, action and attempt, the driver launch with its host-bound
  executable, the granted folders, environment, credentials by name,
  gateway, timeouts, required cleanup and what its carrier works with. The
  entry resolves it from one registry snapshot; its caller receives ids and
  needs `bee.harness.launch` on the definition. The thread records the action
  and `attempt.prepared` in the same transaction.
- Every later step takes the attempt id and reads the row. None accepts a
  spec, a plan or a request. `spec`, `attach`, `start`, `close_stdin` and
  opening a window need the owner and the right `bee.placement.attempt.run`,
  which an agent's session does not hold; `status`, `evidence`, `stop`,
  `cleanup` and `reconcile` need the owner.
- A start is found by its principal and request id before anything that can
  change is read: the same request answers with its attempt, another request
  under the same id is refused.
- `transitions` names who makes each change: the owner stops, the runner the
  row names starts and ends the child, supervision acts on proof it observed,
  the person clears an attempt whose end nobody can prove.
- The row records the physical path, device and inode of each work folder.
  Directly before the child starts they are compared again, and a folder that
  was replaced refuses the start. A replacement after that check is not seen.
- A native claim records the machine's boot before any child exists. A later
  boot proves the attempt ended. On the same boot, a child whose identity was
  never recorded leaves the attempt `uncertain` and its session held until the
  person, who looked for the agent, calls `clear`
  (`bee.placement.attempt.clear`); `clear` refuses while the agent is seen.
- Once a stop is requested the runner writes no more input to the child.
- The spec holds the driver configuration rendered with this attempt's own
  home. No caller can supply `delivery`.
- A window launch may declare `login` evidence. The spec carries a
  `LOGIN_REQUIRED` notice when the selected provider home has no evidence. The
  notice contains only a provider and display command; it does not refuse the
  attempt or certify authentication.
- A launch may declare a private `provider_home` with exact source and
  destination paths for its ambient login and configuration files, plus the
  provider environment roots that must point inside the private attempt home.
  The file list may be empty for an account-free CLI and admits at most eight
  exact projections; an empty list imports no ambient files.
  Native placement checks file projections against that declaration before
  projecting them; only a declared login file may request broker write-back.
  These files do not grant the child access to the rest of the source home.
- `measure_executable` measures one absolute host path read-only
  (`bee.executable-measurement@1`: content sha256, kind, interpreter line,
  size). A spec may carry the plan's `executable` measurement; the runner
  measures again immediately before exec and refuses a change
  (`executable.changed`), recording `executable.measured` otherwise. The
  window between that measurement and the exec is the runtime's.
- A launch may declare `session_end: stdin_close`: the harness ends when
  stdin closes, and the owner asks `close_stdin` once the turn is decided.
  An already exited child returns its attempt with `closed: false` and a reason;
  callers retain the exit evidence without treating it as stdin closure.
  The runner closes it and answers, recording `stdin.closed` or
  `stdin.uncertain` apart from input acceptance and exit; stop and cleanup
  keep signal and cleanup authority.
- A start is refused, and no row is written, when the runtime cannot provide
  `required_cleanup`.
- Execution state (`intended`, `starting`, `running`, `stopping`, `exited`,
  `start_failed`, `uncertain`) and cleanup state (`pending`, `complete`, `uncertain`) are
  separate. Cleanup requires an observed exit, proven absence, or recorded proof that no child was created. A process-group absence proof
  requires a successful, fully decoded process-table query; command failure,
  malformed output and an empty result retain uncertainty. A failed signal
  probe is never evidence that the group is gone.
- Docker start refusal records `child.start_failed` and exposes its recorded reason
  as `start_failure` in status and placement events. An error raised in a runner,
  a runner's exit error and an executor's start error are recorded as a fixed
  reason naming the step and how it ended; their raw text is kept for the
  person alone (`docs/storage`, Failure causes). Threads reports a failed
  launch as `start_failed`; cleanup still requires daemon proof of a stopped or absent container.
- Joined Docker cleanup callers observe the first failure recorded after their
  request, even if a later supervision round completes cleanup before they read
  it. A subsequent request observes the durable completion.
- Signal evidence is not exit evidence. A liveness observation is returned
  beside the recorded state, never folded into it.
- Capabilities: `direct_process` controls the launched pid only,
  `process_group` controls what remains in the created group, and
  `contained_tree` needs a stronger boundary than a process group. A
  descendant that starts its own session escapes a group.

Structured `start` returns a monitored, durable `starting` attempt. Bound
recipients follow owner state notifications through `running` or `start_failed`;
there is no startup timeout field. Stop and declared lifecycle cancellation use
the existing stop operation.
