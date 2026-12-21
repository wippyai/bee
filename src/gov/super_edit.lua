-- SPDX-License-Identifier: MIT
-- Person-confirmed, time-bounded Edit mode (super-edit) for opened Bee areas
-- and headless startup fallback that clears all expiring overlays.
local registry = require("registry")
local security = require("security")
local system = require("system")
local time = require("time")
local uuid = require("uuid")
local hash = require("hash")
local funcs = require("funcs")
local bounds = require("bounds")
local transaction = require("transaction")
local admission = require("admission")
local materialize = require("materialize")

local M = {}

M.EDIT_AREA = "bee.gov.edit_area"
local PROFILE_ID = admission.ACTIVATION_PROFILES_ID
local FORMAT = "2006-01-02T15:04:05.000Z07:00"
local MAX_NAMESPACES = 32
local MAX_PROFILES = 64
local MAX_DURATION_SECONDS = 86400
local ALLOWED_KINDS = {"library.lua", "process.lua", "ns.requirement"}
local APPROVAL_POLICY = "super-edit-person"
local FORBIDDEN_GRANT_PREFIXES = {"security", "funcs.security", "process.security", "registry.apply", "registry.overlay.apply"}

type Object = {[string]: unknown}

local function valid_ns(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > 160 then return nil end
    for part in (value :: string):gmatch("[^.]+") do
        if not part:match("^[a-z][a-z0-9_]*$") then return nil end
    end
    if (value :: string):find("..", 1, true) or (value :: string):sub(1, 1) == "." or (value :: string):sub(-1) == "." then return nil end
    return value :: string
end

local function valid_owner(value: unknown): string?
    if type(value) ~= "string" or #(value :: string) == 0 or #(value :: string) > 160
        or not (value :: string):match("^[a-z][a-z0-9_.-]*:[A-Za-z0-9_.-]+$") then
        return nil
    end
    return value :: string
end

local function ws_id(value: unknown): string?
    if type(value) == "string" and #(value :: string) == 32 and not (value :: string):find("[^0-9a-f]") then return value :: string end
    return nil
end

local function forbidden_grant(grant: string): boolean
    for _, prefix in ipairs(FORBIDDEN_GRANT_PREFIXES) do
        if grant == prefix or grant:sub(1, #prefix + 1) == prefix .. "." then return true end
    end
    return false
end

local function id_set(raw: unknown, label: string): ({[string]: boolean}?, string?)
    local rows = bounds.dense_list(raw == nil and {} or raw, 256, label)
    if not rows then return nil, label .. " must be a bounded list" end
    local set: {[string]: boolean} = {}
    for _, item in ipairs(rows) do
        local v = bounds.id(item)
        if not v or set[v] then return nil, label .. " contains an invalid or duplicate value" end
        set[v] = true
    end
    return set, nil
end

function M.duration(raw: unknown): (string?, string?)
    if type(raw) ~= "string" or #(raw :: string) > 16 then return nil, "duration must be a positive amount in s, m, h, or d" end
    local num_s, unit = (raw :: string):match("^(%d+)([smhd])$")
    local num = tonumber(num_s) or 0
    if not num_s or not unit or num < 1 then return nil, "duration must be a positive amount in s, m, h, or d" end
    local secs = num * (unit == "s" and 1 or unit == "m" and 60 or unit == "h" and 3600 or 86400)
    if secs > MAX_DURATION_SECONDS then return nil, "duration may not exceed 24h" end
    return unit == "d" and (tostring(num * 24) .. "h") or (raw :: string), nil
end

function M.parse_enable(raw: unknown): ({string}?, string?, string?)
    if type(raw) ~= "string" or #(raw :: string) > 256 then return nil, nil, "Edit areas are too long. Enter exact names followed by --for 5m." end
    local fields: {string} = {}
    for item in (raw :: string):gmatch("%S+") do fields[#fields + 1] = item end
    if #fields < 3 or fields[#fields - 1] ~= "--for" then
        return nil, nil, "Enter exact area names followed by --for 5m (up to 24h)."
    end
    local dur, derr = M.duration(fields[#fields])
    if not dur then return nil, nil, derr end
    local ns_list: {string} = {}
    local seen: {[string]: boolean} = {}
    for idx = 1, #fields - 2 do
        local item = valid_ns(fields[idx])
        if not item or seen[item] then return nil, nil, "Use each exact area name once. Wildcards such as * are not allowed." end
        seen[item] = true
        ns_list[#ns_list + 1] = item
    end
    if #ns_list > MAX_NAMESPACES then return nil, nil, "namespace list exceeds its bound" end
    table.sort(ns_list)
    return ns_list, dur, nil
end

function M.is_kernel(ns_raw: unknown, kernel_raw: unknown): boolean
    local req = valid_ns(ns_raw)
    local manifest = admission.protected_kernel_decode(kernel_raw)
    if not req or not manifest then return true end
    return admission.protected_kernel_area(manifest, req) == "protected"
end

function M.covers(listed: string, candidate: string): boolean
    return candidate == listed or candidate:sub(1, #listed + 1) == listed .. "."
end

function M.coverage(listed: string, present: {unknown}, kernel_raw: unknown): {string}
    local result: {string} = {listed}
    local seen: {[string]: boolean} = {[listed] = true}
    for _, raw in ipairs(present) do
        local cand = valid_ns(raw)
        if cand and not seen[cand] and M.covers(listed, cand) and not M.is_kernel(cand, kernel_raw) then
            seen[cand] = true
            result[#result + 1] = cand
        end
    end
    table.sort(result)
    return result
end

function M.area(owner: string, data_raw: unknown): {string}?
    local data = bounds.object(data_raw)
    local listed = data and bounds.dense_list(data.namespaces, 8, "edit area namespaces") or nil
    if not listed or #listed == 0 then return nil end
    local res: {string} = {}
    local seen: {[string]: boolean} = {}
    for _, raw in ipairs(listed) do
        local item = valid_ns(raw)
        if not item or seen[item] or not M.covers(owner, item) then return nil end
        seen[item] = true
        res[#res + 1] = item
    end
    table.sort(res)
    return res
end

function M.enable(config_raw: unknown, ws_raw: unknown, node_raw: unknown, ns_raw: unknown,
    expires_raw: unknown, kernel_raw: unknown, owners_raw: unknown?, present_raw: unknown): (Object?, string?)
    local cfg = bounds.object(config_raw)
    local ws = ws_id(ws_raw)
    local node = type(node_raw) == "string" and (node_raw :: string) ~= "" and (node_raw :: string) or nil
    local expires = type(expires_raw) == "string" and (expires_raw :: string) or nil
    local ns_list = bounds.dense_list(ns_raw, MAX_NAMESPACES, "namespaces")
    local rows = cfg and bounds.dense_list(cfg.profiles, MAX_PROFILES, "profiles") or nil
    local present = bounds.dense_list(present_raw, 16384, "installed namespaces")
    local owners = owners_raw ~= nil and bounds.object(owners_raw) or nil
    if not cfg or not ws or not node or not expires or not ns_list or not rows or not present then
        return nil, "super-edit request is invalid"
    end
    if #ns_list == 0 then return nil, "namespace list is empty" end
    local checked: {string} = {}
    local seen: {[string]: boolean} = {}
    for _, raw in ipairs(ns_list) do
        local item = valid_ns(raw)
        if not item or seen[item] then return nil, "Use each exact area name once. Wildcards such as * are not allowed." end
        if M.is_kernel(item, kernel_raw) then return nil, "kernel namespace is protected: " .. item end
        seen[item] = true
        checked[#checked + 1] = item
    end
    table.sort(checked)
    local replacing: {[string]: boolean} = {}
    for _, item in ipairs(checked) do replacing[item] = true end
    local result: {unknown} = {}
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        if not row then return nil, "activation profiles contain a malformed row" end
        if row.workspace_id == ws and row.source_node == node and type(row.source_workspace) == "string" and replacing[row.source_workspace :: string] then
            return nil, "an activation profile already owns namespace " .. tostring(row.source_workspace) .. "; disable edit mode before enabling it again"
        end
        result[#result + 1] = row
    end
    for _, item in ipairs(checked) do
        local dig = assert(hash.sha256(item))
        local owner = valid_owner(owners and owners[item] or ("bee.super_edit:" .. ws .. "." .. dig))
        if not owner then return nil, "super-edit overlay owner is invalid" end
        result[#result + 1] = {
            workspace_id = ws, source_node = node, source_workspace = item, component = item,
            overlay_owner = owner, approval_policy = APPROVAL_POLICY, resolver = "overlay",
            parameters = {}, expires_at = expires,
            allow = {packages = {item}, namespaces = M.coverage(item, present, kernel_raw), kinds = ALLOWED_KINDS,
                types = {"bee.application"}, databases = {}, grants = {}, modules = {"tty"}, auto_start = false},
        }
    end
    if #result > MAX_PROFILES then return nil, "activation profile limit would be exceeded" end
    local out: Object = {}
    for k, v in pairs(cfg) do out[k] = v end
    out.profiles = result
    return out, nil
end

function M.disable(config_raw: unknown, ws_raw: unknown): (Object?, string?)
    local cfg, ws = bounds.object(config_raw), ws_id(ws_raw)
    local rows = cfg and bounds.dense_list(cfg.profiles, MAX_PROFILES, "profiles") or nil
    if not cfg or not ws or not rows then return nil, "super-edit request is invalid" end
    local result: {unknown} = {}
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        if not row then return nil, "activation profiles contain a malformed row" end
        if not (row.workspace_id == ws and row.expires_at ~= nil) then result[#result + 1] = row end
    end
    local out: Object = {}
    for k, v in pairs(cfg) do out[k] = v end
    out.profiles = result
    return out, nil
end

function M.disable_all(config_raw: unknown): (Object?, {string}?, string?)
    local cfg = bounds.object(config_raw)
    local rows = cfg and bounds.dense_list(cfg.profiles, MAX_PROFILES, "profiles") or nil
    if not cfg or not rows then return nil, nil, "super-edit request is invalid" end
    local result: {unknown} = {}
    local owners: {string} = {}
    local seen: {[string]: boolean} = {}
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        if not row then return nil, nil, "activation profiles contain a malformed row" end
        if row.expires_at ~= nil then
            local owner = valid_owner(row.overlay_owner)
            if not owner then return nil, nil, "super-edit profile has an invalid overlay owner" end
            if not seen[owner] then seen[owner] = true; owners[#owners + 1] = owner end
        else
            result[#result + 1] = row
        end
    end
    table.sort(owners)
    local out: Object = {}
    for k, v in pairs(cfg) do out[k] = v end
    out.profiles = result
    return out, owners, nil
end

-- Decode and validate explicit activation profiles for Settings UI and backend.
function M.decode_profiles(raw: unknown): ({profiles: {Object}}?, string?)
    local data = bounds.object(raw)
    if not data then return nil, "activation profiles are malformed" end
    local rows = bounds.dense_list(data.profiles, MAX_PROFILES, "activation profiles")
    if not rows then return nil, "activation profiles list is malformed" end
    local out: {Object} = {}
    for _, item in ipairs(rows) do
        local p = bounds.object(item)
        if not p then return nil, "activation profile must be an object" end
        local extra = bounds.fields(p, {"workspace_id", "source_node", "source_workspace", "component",
            "overlay_owner", "approval_policy", "resolver", "parameters", "allow", "database_bindings",
            "migration_policies", "applications", "expires_at"})
        if extra then return nil, "activation profile: " .. extra end
        local pws, snode = bounds.id(p.workspace_id), bounds.id(p.source_node)
        local sws, comp = bounds.id(p.source_workspace), bounds.text(p.component, 160)
        local owner, apol = bounds.id(p.overlay_owner), bounds.id(p.approval_policy)
        local resolver = p.resolver == nil and "hub" or p.resolver
        local params = bounds.dense_list(p.parameters == nil and {} or p.parameters, 256, "activation parameters")
        local allow = bounds.object(p.allow)
        if not pws or not snode or not sws or not comp or comp == "" or not owner or not apol
            or (resolver ~= "hub" and resolver ~= "overlay") or not params or not allow then
            return nil, "activation profile identity is invalid"
        end
        local allow_extra = bounds.fields(allow, {"packages", "namespaces", "kinds", "types", "databases", "grants", "modules", "auto_start"})
        if allow_extra then return nil, "activation allowlist: " .. allow_extra end
        if allow.auto_start ~= nil and type(allow.auto_start) ~= "boolean" then
            return nil, "activation allowlist auto_start must be a boolean"
        end
        local auto_start = allow.auto_start ~= false
        local is_se = p.expires_at ~= nil
        local expires_at = ""
        if is_se then
            local exp_text = bounds.text(p.expires_at, 40)
            if not exp_text or not time.parse(FORMAT, exp_text) then
                return nil, "activation profile expires_at must be a UTC timestamp"
            end
            if auto_start then return nil, "a super-edit activation profile must set allow.auto_start false" end
            expires_at = exp_text
        end
        for _, field in ipairs({"packages", "namespaces", "kinds", "types", "databases", "grants", "modules"}) do
            local set, serr = id_set(allow[field], "allowed " .. field)
            if not set then return nil, serr end
            if is_se and field == "grants" then
                for grant in pairs(set) do
                    if forbidden_grant(grant) then return nil, "a super-edit activation profile may not grant " .. grant end
                end
            end
        end
        local copy: Object = {}
        for k, v in pairs(p) do copy[k] = v end
        copy.super_edit = is_se
        copy.expires_at = expires_at
        out[#out + 1] = copy
    end
    return {profiles = out}, nil
end

-- Backend handler for Settings super-edit and headless boot recovery.
function M.backend(raw: unknown): transaction.Result
    local req = bounds.object(raw)
    local op = req and bounds.id(req.operation) or nil
    local auth_action = op == "disable_all" and "bee.gov.super_edit.recover" or "bee.gov.super_edit.execute"
    if not op or not security.can(auth_action, "host-activation-profiles") then
        return transaction.failure("DENIED", "super-edit profile writer is not authorized")
    end
    if op == "disable_all" then
        if not req or bounds.fields(req, {"operation"}) then
            return transaction.failure("INVALID", "boot fallback request is invalid")
        end
    elseif op ~= "enable" and op ~= "disable" and op ~= "status" then
        return transaction.failure("INVALID", "super-edit profile request is invalid")
    end
    local ws = req and ws_id(req.workspace_id) or nil
    if op ~= "disable_all" and (not req or bounds.fields(req, {"operation", "workspace_id", "input"}) or not ws) then
        return transaction.failure("INVALID", "super-edit profile request is invalid")
    end
    local snap = registry.snapshot()
    local profile_entry = snap and bounds.object(snap:get(PROFILE_ID)) or nil
    local pmeta = profile_entry and bounds.object(profile_entry.meta) or nil
    if not snap or not profile_entry or profile_entry.kind ~= "registry.entry"
        or not pmeta or pmeta.type ~= "bee.gov.activation_profiles" then
        return transaction.failure("UNAVAILABLE", "activation profiles unavailable")
    end
    local data = bounds.object(profile_entry.data)
    if not data then return transaction.failure("INVALID", "host activation profiles are malformed") end

    local manifest: admission.ProtectedManifest? = nil
    local areas: {Object} = {}
    local present: {string} = {}
    if op == "status" or op == "enable" then
        local state = snap:state()
        local built: admission.ProtectedManifest? = nil
        local berr: string? = "state unavailable"
        if state then built, _, berr = admission.protected_kernel_build(state.entries) end
        if not built then return transaction.failure("UNAVAILABLE", tostring(berr)) end
        manifest = built
        local seen: {[string]: boolean} = {}
        for _, raw_e in ipairs((state :: Object).entries :: {unknown}) do
            local e = bounds.object(raw_e)
            local ns = e and bounds.id(e.id) and (tostring(e.id):match("^([^:]+):")) or nil
            if ns and not seen[ns] then seen[ns] = true; present[#present + 1] = ns end
            local meta = e and bounds.object(e.meta) or nil
            local title = meta and meta.type == M.EDIT_AREA and bounds.line(meta.title, 160) or nil
            local covered = ns and title and M.area(ns, e and e.data) or nil
            if covered then areas[#areas + 1] = {namespaces = covered, title = title} end
        end
    end

    if op == "status" then
        local decoded, derr = M.decode_profiles(data)
        if not decoded then return transaction.failure("INVALID", derr or "host activation profiles are malformed") end
        local enabled = false
        local grants: {string} = {}
        for _, p in ipairs(decoded.profiles) do
            if p.workspace_id == ws and p.super_edit == true then
                enabled = true
                grants[#grants + 1] = tostring(p.source_workspace) .. " until " .. tostring(p.expires_at)
            end
        end
        table.sort(grants)
        return transaction.success({changed = false, enabled = enabled, protected = manifest, areas = areas,
            message = enabled and ("Edit mode enabled for " .. table.concat(grants, ", ")) or "Edit mode is disabled for this workspace"}, false)
    end

    local updated: Object? = nil
    local notice = ""
    if op == "enable" then
        local ns_list, dur, perr = M.parse_enable(req and req.input)
        if not ns_list or not dur then return transaction.failure("INVALID", perr or "invalid edit mode request") end
        local node = system.node.id()
        if not node then return transaction.failure("UNAVAILABLE", "node identity unavailable") end
        local owners: {[string]: string} = {}
        for _, ns in ipairs(ns_list) do owners[ns] = "bee.super_edit:" .. assert(ws) .. "." .. assert(uuid.v7()) end
        local expires = time.now():add(dur):utc():format(FORMAT)
        local uerr: string? = nil
        updated, uerr = M.enable(data, ws, node, ns_list, expires, manifest, owners, present)
        if not updated then return transaction.failure("INVALID", uerr or "super-edit enable failed") end
        local _, dec_err = M.decode_profiles(updated)
        if dec_err then return transaction.failure("INVALID", dec_err) end
        notice = "Enabled until " .. expires .. " for " .. table.concat(ns_list, ", ")
    elseif op == "disable" then
        local raw_rows = bounds.dense_list(data.profiles, MAX_PROFILES, "profiles")
        if not raw_rows then return transaction.failure("INVALID", "activation profiles list is malformed") end
        for _, raw_p in ipairs(raw_rows) do
            local p = bounds.object(raw_p)
            if p and p.workspace_id == ws and p.expires_at ~= nil then
                local owner = valid_owner(p.overlay_owner)
                if not owner then return transaction.failure("INVALID", "super-edit profile has an invalid overlay owner") end
                local ok_c, cerr = materialize.clear(owner)
                if not ok_c then return transaction.failure("APPLY_FAILED", cerr and cerr.message or "clear edit overlay failed") end
            end
        end
        local derr: string? = nil
        updated, derr = M.disable(data, ws)
        if not updated then return transaction.failure("INVALID", derr or "super-edit disable failed") end
        local _, dec_err = M.decode_profiles(updated)
        if dec_err then return transaction.failure("INVALID", dec_err) end
        notice = "Disabled edit mode for this workspace"
    else
        local owners: {string}? = nil
        local derr: string? = nil
        updated, owners, derr = M.disable_all(data)
        if not updated or not owners then return transaction.failure("INVALID", derr or "disable_all failed") end
        if #owners == 0 then return transaction.success({changed = false, message = "No super-edit profiles are active"}, false) end
        for _, owner in ipairs(owners) do
            local ok_c, cerr = materialize.clear(owner)
            if not ok_c then return transaction.failure("APPLY_FAILED", cerr and cerr.message or "clear edit overlay failed") end
        end
        local _, dec_err = M.decode_profiles(updated)
        if dec_err then return transaction.failure("INVALID", dec_err) end
        notice = "Disabled all super-edit profiles for boot recovery"
    end
    local changes = assert(snap:changes())
    local _, upd_err = changes:update({id = PROFILE_ID, kind = "registry.entry", data = updated, meta = pmeta})
    if upd_err then return transaction.failure("CONFLICT", tostring(upd_err)) end
    local _, aerr = changes:apply()
    if aerr then return transaction.failure("CONFLICT", tostring(aerr)) end
    return transaction.success({changed = true, message = notice}, false)
end

-- Public Settings facade (checks broker-minted Settings application actor and exact workspace).
function M.facade(raw: unknown): transaction.Result
    local req = bounds.object(raw)
    local fields = req and bounds.fields(req, {"operation", "workspace_id", "input"})
    local op = req and bounds.id(req.operation) or nil
    local ws = req and ws_id(req.workspace_id) or nil
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta()) or nil
    if fields or not req or (op ~= "enable" and op ~= "disable" and op ~= "status")
        or not ws or not actor or not meta
        or meta.definition_id ~= "bee.apps.settings.app:app"
        or meta.workspace_id ~= ws then
        return transaction.failure("DENIED", "edit mode is available only from Bee Settings")
    end
    if (op == "enable" and (type(req.input) ~= "string" or #(req.input :: string) > 1024))
        or (op ~= "enable" and req.input ~= nil) then
        return transaction.failure("INVALID", "edit mode request is invalid")
    end
    local scope, serr = security.named_scope("bee.gov:super_edit_execution_scope")
    if not scope then return transaction.failure("UNAVAILABLE", tostring(serr or "edit mode scope unavailable")) end
    local res, cerr = funcs.new():with_scope(scope):call("bee.gov:super_edit_backend", req)
    if cerr then return transaction.failure("UNAVAILABLE", tostring(cerr)) end
    local reply = bounds.object(res)
    if not reply or type(reply.ok) ~= "boolean" or type(reply.replayed) ~= "boolean" then
        return transaction.failure("INTERNAL", "edit mode backend returned a malformed reply")
    end
    return reply :: transaction.Result
end

function M.recovery_facade(raw: unknown): transaction.Result
    local req = bounds.object(raw)
    if not req or bounds.fields(req, {"operation"}) or req.operation ~= "disable_all"
        or not security.can("bee.gov.super_edit.recover", "host-startup") then
        return transaction.failure("DENIED", "boot fallback is available only to the native local host")
    end
    local scope, serr = security.named_scope("bee.gov:super_edit_recovery_scope")
    if not scope then return transaction.failure("UNAVAILABLE", tostring(serr or "edit-mode recovery scope unavailable")) end
    local res, cerr = funcs.new():with_scope(scope):call("bee.gov:super_edit_backend", req)
    if cerr then return transaction.failure("UNAVAILABLE", tostring(cerr)) end
    local reply = bounds.object(res)
    if not reply or type(reply.ok) ~= "boolean" or type(reply.replayed) ~= "boolean" then
        return transaction.failure("INTERNAL", "edit-mode recovery backend returned a malformed reply")
    end
    return reply :: transaction.Result
end

return M
