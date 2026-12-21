-- MIT. Replica fixtures remove their synthetic sources and governed slot rows after their assertions.
local replicas = require("replicas")
local fixtures = require("fixtures")
local M = {}

function M.run(cases, sources: {string}, options)
    local cleanup_gov = fixtures.gov_cleanup()
    local ok, result = pcall(cases, options)
    local store = assert(replicas.open())
    local tx = assert(store.db:begin())
    for _, source in ipairs(sources) do
        for _, table_name in ipairs({"bee_sync_distribution_cursors", "bee_sync_replica_chunks",
            "bee_sync_replica_transfers", "bee_sync_replica_versions", "bee_sync_replica_sources"}) do
            local _, problem = tx:execute("DELETE FROM " .. table_name .. " WHERE source_owner = ?", {source})
            assert(not problem, tostring(problem))
        end
    end
    assert(tx:commit())
    assert(replicas.close(store))
    for i = #sources, 1, -1 do sources[i] = nil end
    cleanup_gov()
    if not ok then error(tostring(result)) end
    return result
end

return M
