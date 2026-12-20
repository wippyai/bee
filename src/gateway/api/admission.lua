-- MIT. Shared HTTP admission for Gateway endpoints.
local http = require("http")
local gateway = require("gateway")
local M = {}
type Kind = "tool" | "hook"
type Rejection = {ok: false, status: number, message: string}
type Admission = {ok: true, action_id: string, binding: gateway.Binding, drain: gateway.Drain}
type Result = Rejection | Admission

local function rejection(status: number, message: string): Rejection
    return {ok = false, status = status, message = message}
end

function M.headers(request: http.Request): (string?, string?, Rejection?)
    local action_id = request:param("action")
    if not action_id or action_id == "" then return nil, nil, rejection(http.STATUS.NOT_FOUND, "no action") end
    if request:header("Origin") then return nil, nil, rejection(http.STATUS.FORBIDDEN, "browser origins are not admitted") end
    local authorization = request:header("Authorization") or ""
    local token = authorization:match("^Bearer%s+(%S+)$")
    if not token then return nil, nil, rejection(http.STATUS.UNAUTHORIZED, "bearer token required") end
    return action_id, token, nil
end

function M.check(request: http.Request, kind: Kind): Result
    local action_id, token, refused = M.headers(request)
    if not action_id or not token then return assert(refused) end
    local binding, drain, refusal = gateway.admit_transport(token, action_id, kind, request:host() or "")
    if not binding or not drain then
        local fault = refusal and refusal.error or {code = "UNAUTHENTICATED", message = "refused"}
        return rejection(gateway.auth_status(fault.code), fault.message)
    end
    return {ok = true, action_id = action_id, binding = binding, drain = drain}
end

return M