-- MIT. What an owner learns when a request it asked for ends, inside the
-- transaction that ends it.
type Object = {[string]: unknown}
type Ended = {
    approval_id: string, owner_node: string, workspace_id: string, requester_id: string, requester_definition: string?,
    -- approved, denied, expired, withdrawn, superseded or invalidated
    outcome: string,
    decider_id: string?, decider_definition: string?, decision_id: string,
    operation: string, input_digest: string?, payload: Object, proposal: Object,
    proposal_digest: string, reviewed_digest: string,
    response: unknown, at: string,
}
return {}
