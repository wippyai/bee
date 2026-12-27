-- MIT. The databases the packages of a request keep for themselves, and the
-- one wording of them every surface shows. The host provides each to its
-- package alone; it stays after the package is removed.
local bounds = require("bounds")
local M = {}
M.MAX_ITEMS = 64
M.MAX_MIGRATIONS = 1024
type Item = {component: string, id: string, migrations: {string}}

function M.items(raw: unknown): ({Item}?, string?)
    if raw == nil then return {}, nil end
    local rows, rows_error = bounds.array(raw, M.MAX_ITEMS, "databases")
    if not rows then return nil, rows_error end
    local items: {Item} = {}
    for index, row in ipairs(rows) do
        local value = bounds.object(row)
        local component, id = value and bounds.line(value.component, 160), value and bounds.id(value.id)
        local migrations = value and bounds.unique_lines(value.migrations, "migrations", M.MAX_MIGRATIONS, 160)
        if not value or bounds.fields(value, {"component", "id", "migrations"}) or not component or not id or not migrations then
            return nil, "database " .. tostring(index) .. " is malformed"
        end
        items[index] = {component = component, id = id, migrations = migrations}
    end
    return items, nil
end

-- lines words each database for a request about one package; a database of
-- another package the request brings in names it.
function M.lines(items: {Item}, component: unknown, removing: boolean): {string}
    local lines: {string} = {}
    for _, item in ipairs(items) do
        local own = item.component == component
        local count = #item.migrations
        local prepared = count > 0 and " (" .. tostring(count) .. (count == 1 and " migration)" or " migrations)") or ""
        if removing then lines[#lines + 1] = (own and "Its" or item.component .. "'s") .. " own database stays"
        else lines[#lines + 1] = (own and "Keeps" or item.component .. " keeps") .. " its own database, which stays after removal" .. prepared end
    end
    return lines
end

-- details is the same list with the database and its migrations by id.
function M.details(items: {Item}, component: unknown, removing: boolean): {string}
    local lines: {string} = {}
    for index, line in ipairs(M.lines(items, component, removing)) do
        lines[#lines + 1], lines[#lines + 2] = line, "  " .. items[index].id
        for _, id in ipairs(items[index].migrations) do lines[#lines + 1] = "  " .. id end
    end
    return lines
end

return M
