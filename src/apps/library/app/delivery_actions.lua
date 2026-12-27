-- SPDX-License-Identifier: MIT
-- Library governed install, remove, go-back, share, and follow actions.
local uuid = require("uuid")
local funcs = require("funcs")
local confirmation = require("confirmation")
local model = require("model")
local governed = require("governed")
local hub = require("hub")

local M = {}

local function new_key(): string
    local value, err = uuid.v4()
    if err or not value then error("allocate delivery idempotency key") end
    return value
end

type Object = {[string]: unknown}
type Gesture = "enter" | "space" | "click" | "shortcut"
type Callbacks = {running: () -> boolean, gesture: () -> Gesture, call: ((string, unknown) -> (unknown?, unknown?))?}
type Actions = {
    invoke: (unknown) -> governed.Reply?,
    refresh_activations: () -> (),
    refresh_governed: () -> (),
    remove_now: (model.Removal) -> (),
    recover_now: (model.Row) -> (),
    share_now: (model.Row) -> (),
    install_now: (model.Row, boolean?) -> (),
    review_hub_now: (Object) -> (),
    confirm_hub_now: () -> (),
    open_version_now: (model.Row) -> (),
}

function M.new(state: model.State, review: confirmation.State, _wake: () -> (), callbacks: Callbacks): Actions
    local gov, hubs = state.governed, state.hub
    local pending_hub: Object? = nil
    local pending_digest: string? = nil

    local call_fn = callbacks.call or function(target: string, request: unknown): (unknown?, unknown?)
        return funcs.new():call(target, request)
    end

    local function invoke(request: unknown): governed.Reply?
        local raw, err = call_fn(governed.CALL, request)
        if err then return governed.reply({ok = false, value = nil, error = {code = "UNAVAILABLE", message = tostring(err)}}) end
        return governed.reply(raw)
    end

    local function refresh_activations()
        if governed.apply_list(gov, invoke(governed.list_request(gov))) then
            local latest = gov.installs[1]
            if latest then state.notice = governed.phase_notice(latest) end
        end
    end

    local function refresh_governed()
        local failures: {string} = {}
        local function note()
            if gov.notice ~= "" then failures[#failures + 1] = gov.notice end
        end
        governed.apply_available(gov, invoke(governed.available_request(gov))); note()
        governed.apply_list(gov, invoke(governed.list_request(gov))); note()
        state.notice = failures[1] or ""
    end

    local function remove_now(removal: model.Removal)
        local current = governed.find_install(gov, removal.app)
        local gen = removal.generation or (current and current.generation or nil)
        local req = removal.kind == "back" and governed.back_request(gov, removal.app, gen)
            or governed.remove_request(gov, removal.app, gen)
        local answer = invoke(req)
        if not answer then state.notice = "No answer yet; try Refresh"; return end
        if answer.ok then
            refresh_governed()
            state.notice = removal.kind == "back" and (removal.name .. " went back to " .. tostring(removal.baseline))
                or (removal.name .. " was removed")
            return
        end
        gov.fault = answer.error.code .. ": " .. answer.error.message
        state.notice = answer.error.code == "BLOCKED"
            and ("Removing " .. removal.name .. " stopped; Technical says why")
            or "That did not go through; Technical says why"
    end

    -- recover_now installs again what an application left out was approved for,
    -- once what it waited for is back.
    local function recover_now(row: model.Row)
        if not row.app then return end
        local answer = invoke(governed.recover_request(gov, row.app))
        if not answer then state.notice = "No answer yet; try Refresh"; return end
        if not answer.ok then
            gov.fault = answer.error.code .. ": " .. answer.error.message
            state.notice = "That did not go through; Technical says why"
            return
        end
        refresh_governed()
        local current = governed.find_install(gov, row.app)
        state.notice = row.name .. (current and current.phase == "installed" and " was recovered" or " is still left out")
    end

    local function share_now(row: model.Row)
        if not model.can_share(row) or not row.app then
            state.notice = "Only an application made on this bee can be shared from here"; return
        end
        local raw, err = call_fn(governed.SHARE, governed.share_request(gov, row.app, row.version))
        local answer = not err and governed.reply(raw) or nil
        if not answer then state.notice = "No answer yet; try again"; gov.fault = tostring(err or "no reply"); return end
        if answer.ok then state.notice = row.name .. " " .. row.version .. " is shared with your hive"; return end
        gov.fault = answer.error.code .. ": " .. answer.error.message
        state.notice = "Sharing " .. row.name .. " did not go through; Technical says why"
    end

    local function install_now(row: model.Row, follow: boolean?)
        local item: governed.Available? = nil
        for _, cand in ipairs(gov.available) do
            if governed.available_key(cand) == row.available_key then item = cand end
        end
        if not item then state.notice = "That version is no longer shared; try Refresh"; return end
        local answer = invoke(governed.install_request(gov, item, follow))
        if not answer then state.notice = "No answer yet; try Refresh"; return end
        if answer.ok then
            refresh_governed()
            state.notice = "Approval waits in Needs you"
            return
        end
        gov.fault = answer.error.code .. ": " .. answer.error.message
        state.notice = answer.error.message
    end

    local function review_hub_now(request: Object)
        local preview_req: Object = {
            operation = "preview_hub", workspace_id = request.workspace_id,
            component = request.component, version = request.version,
            parameters = request.parameters,
            artifact_digest = request.artifact_digest,
        }
        local answer = invoke(preview_req)
        if governed.set_hub_review(gov, answer) and answer and answer.ok then
            local rev = gov.hub_review
            local expected = type(request.artifact_digest) == "string" and (request.artifact_digest :: string) or nil
            if rev and expected and rev.artifact_digest ~= expected then
                pending_hub, pending_digest = nil, nil
                governed.clear_hub_review(gov)
                gov.fault = "CONFLICT: Hub package artifact changed during preview"
                hubs.notice = gov.fault
                return
            end
            if rev and gov.hub_review_ready then
                pending_hub = request
                pending_digest = rev.artifact_digest
            else
                pending_hub, pending_digest = nil, nil
            end
            hubs.notice = ""
        else
            pending_hub, pending_digest = nil, nil
            hubs.notice = gov.notice ~= "" and gov.notice or "Changes could not be read"
        end
    end

    local function confirm_hub_now()
        local rev = gov.hub_review
        if not pending_hub or not pending_digest or not rev or not gov.hub_review_ready
            or rev.artifact_digest ~= pending_digest
            or (hubs.selected ~= nil and pending_hub.component ~= hubs.selected)
            or (hubs.selected_version ~= nil and pending_hub.version ~= hubs.selected_version) then
            hubs.notice = "Review this package version first"; return
        end
        local target: Object = {
            component = pending_hub.component, version = pending_hub.version,
            digest = pending_digest,
        }
        local opened, oerr = confirmation.open(review, "hub.install", target, "inline",
            "Confirm application install", "Request approval for this application version")
        if not opened then hubs.notice = oerr or "Confirmation is unavailable"; return end
        local accepted, aerr = confirmation.accept(review, target, callbacks.gesture())
        if not accepted then hubs.notice = aerr or "Confirmation failed"; return end
        local install_req: Object = {}
        for k, v in pairs(pending_hub) do install_req[k] = v end
        install_req.artifact_digest = pending_digest
        local answer = invoke(install_req)
        if not answer then hubs.notice = "No answer yet; try again"; return end
        if answer.ok then
            pending_hub, pending_digest = nil, nil
            governed.clear_hub_review(gov)
            refresh_governed()
            hub.show(hubs, "catalog")
            model.show_tab(state, "installed")
            hubs.notice = ""
            state.notice = "Approval waits in Needs you"
        else
            gov.fault = answer.error.code .. ": " .. answer.error.message
            hubs.notice = answer.error.code == "CONFLICT" and gov.fault or answer.error.message
            if answer.error.code == "CONFLICT" then
                pending_hub, pending_digest = nil, nil
                governed.clear_hub_review(gov)
            end
        end
    end

    local function open_version_now(row: model.Row)
        gov.selected_slot = row.app
        gov.selected_available_key = row.available_key
    end

    return {
        invoke = invoke, refresh_activations = refresh_activations, refresh_governed = refresh_governed,
        remove_now = remove_now, recover_now = recover_now, share_now = share_now, install_now = install_now,
        review_hub_now = review_hub_now, confirm_hub_now = confirm_hub_now, open_version_now = open_version_now,
    }
end

M.new_key = new_key
return M
