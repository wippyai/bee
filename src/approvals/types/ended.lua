-- MIT. What a request's owner learns when it ends, inside that transaction.
type Object = {[string]: unknown}
type Ended = {
    approval_id: string, owner_node: string, workspace_id: string, requester_id: string, requester_definition: string?,
    outcome: string,
    decider_id: string?, decider_definition: string?, decision_id: string,
    operation: string, input_digest: string?, payload: Object, proposal: Object,
    proposal_digest: string, reviewed_digest: string,
    response: unknown, at: string,
}
return {}
