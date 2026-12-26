-- SPDX-License-Identifier: MIT
local bounds = require("bounds")
local ended = require("ended")
local grants = require("grants")
local M = {}
type Selection = {workspace: string, profile: string, digest: string, network: string, policy: string}
type Approval = {approval_id: string, proposal_digest: string}
type Receipt = {grant_id: string?, state: string, selection_digest: string, approval_id: string, proposal_digest: string, address: string?}
type IO = {
    load: () -> (Receipt?, string?), save: (Receipt) -> string?,
    request: (Selection) -> (Approval?, string?), await: (Approval) -> (string?, string?),
    check: (Receipt, Selection) -> string?, provision: (Selection) -> (string?, string?),
    activate: (Receipt) -> string?, progress: (string) -> (),
}
function M.prepare(io: IO, selected: Selection): (Receipt?, string?)
    local receipt, load_error = io.load()
    if load_error then return nil, load_error end
    if receipt and receipt.selection_digest ~= selected.digest then return nil, "Docker environment selection changed; review its admission again" end
    if receipt and receipt.state == "denied" then return nil, "The person declined Docker network and gateway admission" end
    if receipt and (receipt.state == "approved" or receipt.state == "revoked") then
        local authority_error = io.check(receipt,selected)
        if authority_error then return nil,authority_error end
        io.progress("Connecting the approved Docker gateway")
        local address, provision_error = io.provision(selected)
        if not address then return nil, provision_error or "Approved Docker network is unavailable" end
        local refreshed: Receipt = {grant_id = receipt.grant_id,state = receipt.state, selection_digest = receipt.selection_digest,
            approval_id = receipt.approval_id, proposal_digest = receipt.proposal_digest, address = address}
        local save_error = io.save(refreshed)
        if save_error then return nil, save_error end
        local activate_error = io.activate(refreshed)
        if activate_error then return nil, activate_error end
        return refreshed, nil
    end
    if not receipt then
        io.progress("Waiting for approval to provision the Docker network and restricted Bee gateway")
        local approval, request_error = io.request(selected)
        if not approval then return nil, request_error or "Docker environment approval could not be recorded" end
        receipt = {grant_id = approval.approval_id .. ":grant",state = "pending", selection_digest = selected.digest, approval_id = approval.approval_id,
            proposal_digest = approval.proposal_digest}
        local saved = io.save(receipt)
        if saved then return nil, saved end
    end
    local approval: Approval = {approval_id = receipt.approval_id, proposal_digest = receipt.proposal_digest}
    local decision, wait_error = io.await(approval)
    if wait_error then return nil, wait_error end
    if decision ~= "approved" and decision ~= "denied" then
        return nil, "Docker environment approval " .. tostring(decision or "is unavailable") .. "; no launch occurred"
    end
    if decision == "denied" then
        receipt.state = "denied"
        local saved = io.save(receipt)
        return nil, saved or "The person declined Docker network and gateway admission"
    end
    local authority_error = io.check(receipt,selected)
    if authority_error then return nil,authority_error end
    io.progress("Provisioning the approved Docker network and restricted gateway")
    local address, provision_error = io.provision(selected)
    if not address then return nil, provision_error or "Docker environment provisioning outcome is unknown" end
    receipt.state, receipt.address = "approved", address
    local saved = io.save(receipt)
    if saved then return nil, saved end
    local activate_error = io.activate(receipt)
    if activate_error then return nil, activate_error end
    io.progress("Docker network and Bee gateway ready")
    return receipt, nil
end
-- decided grants the requester the exact environment the person approved,
-- until it is revoked.
function M.decided(issue: grants.Issue, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local network = bounds.id(request.payload.network)
    if not network or not request.input_digest then return "INVALID_STATE: the Docker environment request is malformed" end
    return issue({domain = "docker_environment", subject = request.owner_node, audience = network, terms = {kind = "until_revoked", time_basis = "absolute"},
        metadata = {selection_digest = request.input_digest, network = network}})
end
return M
