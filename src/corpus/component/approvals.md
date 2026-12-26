# Bee approvals

The approval owner for one node: ask, decide, grants. The lifecycle and its
rules are in [approvals](../docs/approvals.md).

A decision commits the request's transition, the owner's rows, the grant and
the thread record in one transaction. `bee.approvals.binding:handlers` is the
host's list of owners: activation, credentials configuration, gateway access,
Docker environment, Hub installation and publication, agent capabilities,
folder trust, session allowances and runtime leases. A handler gets its
owner's scoped rows and a single-use grant writer; what it needs of the world
is read by its `resolve` before the transaction. An owner with external work names its demand worker, which is started
after the commit and reads its own rows at boot.

`bee.approvals.binding:outcome` is the in-process seam for owners: `report`
records what became of the work in the transaction that settles the owner's
rows, and `spend` uses the requester's grant once with the caller's operation.
`bee.approvals.binding:ask` files a request and waits for its end. Grants no
request ends in go through `consent` of `bee.approvals.grants:store`. The folders
an attempt holds are such grants, in the domain `attempt`; they appear in the
person's access list while the agent lives, and `revoke` ends every attempt that
holds or rests on the grant in the same transaction.

The worker (`bee.approvals.service:worker`) follows committed changes of the
request table and tells the node of each change marked untold, also of those
made while it was down. It expires requests at their deadline, sends each outcome once
to the session that asked and prunes settled requests after retention, once
their notice is accepted.

Governance activation asks for a session under
`bee.security.approvals:session_relay_policy`; the owner records that session
as `requesting_session` and tells it the outcome.

Operation owners word their requests in Needs you with a
`meta.type: bee.approvals.display` entry naming `meta.operation_ref`. Its data
may set `requester` (who asks, such as `Agent`), `duration`, `lasting` (show
the duration as how long the approval lasts), `consequence`, `subject` (what a
failed effect was, such as `Installation`), `approved` (the approval verb,
such as `Confirmed`) and `form` (`allowance` decides a peer's session access
in the allowance form). Without a display, a requester with an application
principal is `App` and any other host component is `Bee`; a decision or grant
event recorded from an application principal is the person's own.

Approver policies are host-owned under
`bee.security.approvals:approver_policies`: each names its approvers and the
longest request or window lifetime it allows, and permits a window without
expiry only with `allow_permanent: true`. The operations `feed_snapshot`,
`feed_read_after`, `read`, `decide` and `withdraw` declare Hive
operations under `hive: policy`; the host ceiling decides what a mapped remote
principal may call. Grant administration has no Hive operation.

| Namespace | Responsibility |
|---|---|
| `bee.approvals.binding` | Callable operations, the handler list, grant operations and the outcome seam |
| `bee.approvals.persist` | Request storage, thread projection and session notices |
| `bee.approvals.grants` | The grant table and its use receipts |
| `bee.approvals.migrations` | The schema: requests, grants, grant uses |
| `bee.approvals.env` | Host-linked approver policies |
| `bee.approvals.types` | The ended request handed to owners, runtime leases and window durations |
| `bee.approvals.service` | The worker and the Hive route |
| `bee.approvals.app` | Confirmation model and dialog |
| `bee.approvals.inbox.app` | Needs you |

The host-selected counts-only `bee.approvals.binding:node_summary` accepts an
empty object and requires `bee.approvals.summary` on `node`. It returns
`{ok=true,value={pending_approvals=N}}` for pending, unexpired requests owned by
this native node. It exposes no request contents or decision authority.
