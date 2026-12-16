-- MIT. A security policy grants its rules to every actor placed in the groups
-- it joins, and the owner of a group's namespace decides who is placed there.
-- A policy therefore joins only groups in namespaces its own package owns.
local M = {}

M.KINDS = {["security.policy"] = true, ["security.policy.expr"] = true} :: {[string]: boolean}

function M.names(raw: unknown): {string}
    if type(raw) == "string" then return {raw} end
    local result: {string} = {}
    if type(raw) ~= "table" then return result end
    for _, item in ipairs(raw) do
        if type(item) == "string" then result[#result + 1] = item end
    end
    return result
end

-- groups qualifies each group a policy joins as the runtime does: a name with
-- no namespace before its first colon takes the policy's namespace.
function M.groups(id: string, data: unknown): {string}
    local namespace = id:match("^([^:]*):") or ""
    local result: {string} = {}
    if type(data) ~= "table" then return result end
    for _, name in ipairs(M.names(data.groups)) do
        local group_namespace, group = name:match("^([^:]*):(.*)$")
        if not group_namespace then group_namespace, group = "", name end
        result[#result + 1] = (group_namespace ~= "" and group_namespace or namespace) .. ":" .. group
    end
    return result
end

-- refusal names the first group whose namespace `owns` does not attribute to
-- the policy's own package.
function M.refusal(id: string, groups: {string}, owns: (string) -> boolean): string?
    for _, group in ipairs(groups) do
        if not owns(group:match("^([^:]*):") or "") then
            return "security policy " .. id .. " joins " .. group .. ", a group in a namespace its package does not own"
        end
    end
    return nil
end

return M
