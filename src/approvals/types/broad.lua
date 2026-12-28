-- MIT. The broad authority a request asks the person for: what each entry may
-- do, and the one wording of it every surface shows. A person reads the list
-- grouped by what it lets the package do, most powerful first, with the
-- entries behind each line on request. A list that does not decode whole is
-- malformed, and a malformed list is never approved.
local bounds = require("bounds")
local M = {}
M.MAX_ITEMS = 256
M.MAX_BYTES = 4096
-- One power of one entry: kind is the entry's kind and of what the power
-- reaches, for a power that names it.
type Item = {entry: string, kind: string, power: string, of: string?}
type Power = {id: string, says: string}
-- Every power a request may ask for, most powerful first. %s stands for what
-- the power reaches.
local POWERS: {Power} = {
    {id = "self_grant", says = "can grant itself any permission"},
    {id = "anything", says = "can do anything in this Bee"},
    -- Stated beside any other power here that reaches the causes.
    {id = "causes", says = "can read the raw text of failures kept on this node"},
    {id = "group", says = "has every permission of the group %s"},
    {id = "control", says = "can read and control this Bee"},
    {id = "registry", says = "can read and change Bee's registry"},
    {id = "identity", says = "acts under the identity %s"},
    {id = "allows", says = "is allowed %s"},
    {id = "folder", says = "can use the folder %s"},
    {id = "folders", says = "can use a folder on this machine"},
    {id = "database_file", says = "opens the database file %s"},
    {id = "database_server", says = "connects to the database server %s"},
    {id = "starts", says = "starts by itself"},
    {id = "environment", says = "reads this machine's environment variables"},
    {id = "variable", says = "keeps a setting in %s"},
    {id = "host", says = "runs on the host %s"},
    {id = "listens", says = "listens on the network address %s"},
    {id = "routes", says = "adds routes to the server %s"},
    {id = "answers", says = "answers requests to the router %s"},
    {id = "serves", says = "serves files on the server %s"},
    {id = "serves_folder", says = "serves the files of %s"},
    {id = "middleware", says = "handles requests with %s"},
    {id = "provider", says = "becomes the default provider of %s"},
    {id = "contract", says = "answers the contract %s"},
    {id = "denies", says = "denies %s"},
}
local RANK: {[string]: integer} = {}
for index, power in ipairs(POWERS) do RANK[power.id] = index end

-- Bee runs its own background services on this host under this group.
local WORKERS = "bee:workers"
local WORKER_GROUP = "wippy.security:process of wippy/security"
local ON_WORKERS = "runs in Bee's own worker group"

-- phrase words one power as "runs on the host bee:workers".
function M.phrase(power: string, of: string?): string
    if power == "host" and of == WORKERS then return ON_WORKERS end
    local says = POWERS[assert(RANK[power], "unknown power " .. power)].says
    local before, after = says:match("^(.-)%%s(.*)$")
    return before and before .. tostring(of) .. after or says
end

-- statement names the entry and its power, for the person who wants to know
-- which part of the package a line stands for.
function M.statement(item: Item): string
    return item.entry .. " " .. M.phrase(item.power, item.of)
end

function M.items(raw: unknown): ({Item}?, string?)
    if raw == nil then return {}, nil end
    local rows, rows_error = bounds.array(raw, M.MAX_ITEMS, "broad")
    if not rows then return nil, rows_error end
    local items: {Item}, seen: {[string]: boolean} = {}, {}
    for index, row in ipairs(rows) do
        local value = bounds.object(row)
        local entry, kind, power = value and bounds.id(value.entry), value and bounds.id(value.kind), value and bounds.id(value.power)
        local of = value and bounds.line(value.of, M.MAX_BYTES) or nil
        if not value or bounds.fields(value, {"entry", "kind", "power", "of"}) or not entry or not kind or not power or not RANK[power]
            or (of ~= nil) ~= (POWERS[RANK[power]].says:find("%s", 1, true) ~= nil) or (value.of ~= nil and not of) then
            return nil, "broad item " .. tostring(index) .. " is malformed"
        end
        local item: Item = {entry = entry, kind = kind, power = power, of = of}
        local statement = M.statement(item)
        if seen[statement] then return nil, "broad lists " .. statement .. " twice" end
        seen[statement] = true
        items[index] = item
    end
    return items, nil
end

type Group = {phrase: string, items: {Item}}

local function groups(items: {Item}): {Group}
    local found: {Group}, by_phrase: {[string]: Group} = {}, {}
    for _, item in ipairs(items) do
        local phrase = M.phrase(item.power, item.of)
        local group = by_phrase[phrase]
        if not group then
            group = {phrase = phrase, items = {}}
            by_phrase[phrase], found[#found + 1] = group, group
        end
        group.items[#group.items + 1] = item
    end
    table.sort(found, function(a: Group, b: Group): boolean
        local left, right = RANK[a.items[1].power], RANK[b.items[1].power]
        if left ~= right then return left < right end
        return a.phrase < b.phrase
    end)
    -- Services that run on Bee's worker host under its services' group do both
    -- as one thing: they run the way Bee's own services do.
    local host, permissions = by_phrase[ON_WORKERS], by_phrase[M.phrase("group", WORKER_GROUP)]
    if not host or not permissions or #host.items ~= #permissions.items then return found end
    local on_host: {[string]: boolean} = {}
    for _, item in ipairs(host.items) do on_host[item.entry] = true end
    for _, item in ipairs(permissions.items) do if not on_host[item.entry] then return found end end
    permissions.phrase = ON_WORKERS .. " with all its permissions"
    local joined: {Group} = {}
    for _, group in ipairs(found) do
        if group == host then for _, item in ipairs(host.items) do permissions.items[#permissions.items + 1] = item end
        else joined[#joined + 1] = group end
    end
    return joined
end

local NOUNS: {[string]: string} = {["process.service"] = "service", ["security.policy"] = "rule", ["security.policy.expr"] = "rule"}

-- line is one group as a sentence with how many entries it stands for.
local function line(group: Group): string
    local entries: {[string]: boolean}, count = {}, 0
    local noun = NOUNS[group.items[1].kind] or "part"
    for _, item in ipairs(group.items) do
        if not entries[item.entry] then entries[item.entry], count = true, count + 1 end
        if (NOUNS[item.kind] or "part") ~= noun then noun = "part" end
    end
    local counted = tostring(count) .. " " .. noun .. (count == 1 and "" or "s")
    if group.items[1].power == "starts" and noun == "service" then
        return "Starts " .. tostring(count) .. " background " .. noun .. (count == 1 and "" or "s") .. " by itself"
    end
    return group.phrase:sub(1, 1):upper() .. group.phrase:sub(2) .. " (" .. counted .. ")"
end

-- lines is the list a person reads and approves.
function M.lines(items: {Item}): {string}
    local result: {string} = {}
    for _, group in ipairs(groups(items)) do result[#result + 1] = line(group) end
    return result
end

-- details is the same list with each entry's own statement under its line.
function M.details(items: {Item}): {string}
    local result: {string} = {}
    for _, group in ipairs(groups(items)) do
        result[#result + 1] = line(group)
        for _, item in ipairs(group.items) do result[#result + 1] = "  " .. M.statement(item) end
    end
    return result
end

return M
