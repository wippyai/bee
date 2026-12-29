-- MIT. An attempt's folder trust: recorded before publication, published while
-- consent stands and removed when the attempt ends.
local sql = require("sql")
local json = require("json")
local bounds = require("bounds")
local homes = require("homes")
local trust = require("trust")
local grants = require("grants")
local profile_grants = require("profile_grants")
local types = require("types")
local store = require("store")
local transaction = require("transaction")
local M = {}
type Object = {[string]: unknown}
type Trust = {home: string, mapping: Object, grant_id: string, document: string?, published: boolean?}
local function recorded(row: store.Row): (Trust?, string?)
    if row.trust_json == nil then return nil, nil end
    local value = bounds.object((json.decode(tostring(row.trust_json))))
    local mapping, home, grant_id = value and bounds.object(value.mapping), value and bounds.text(value.home, 512), value and bounds.id(value.grant_id)
    if not mapping or not home or not grant_id then return nil, "Invalid recorded folder trust destination" end
    local document: string? = nil
    if value and value.document ~= nil then
        document = bounds.text(value.document, types.MAX_COMPOSED_CONFIGURATION_BYTES)
        if not document then return nil, "Recorded folder trust document is corrupt" end
    end
    local published: boolean? = nil
    if value and value.published ~= nil then
        if type(value.published) ~= "boolean" then return nil, "Recorded folder trust publication is corrupt" end
        published = value.published == true
    end
    return {mapping = mapping, home = home, grant_id = grant_id, document = document, published = published}, nil
end
-- The record with whether the trust may be in the provider file.
local function marked(row: store.Row, published: boolean): string?
    local value = bounds.object((json.decode(tostring(row.trust_json))))
    if not value then return nil end
    value.published = published
    return (json.encode(value))
end
-- Records trust while consent stands. document is the trust file without it,
-- written back on end.
function M.bind(db: sql.DB, attempt: string, consent: grants.Grant, home: string, mapping: Object, document: string?): string?
    if document and #document > types.MAX_COMPOSED_CONFIGURATION_BYTES then return "The authored configuration exceeds its bound" end
    local parameters = bounds.object(consent.scope.parameters)
    local encoded = json.encode({grant_id = consent.grant_id, parent_grant_id = parameters and bounds.id(parameters.parent_grant_id), home = home, mapping = mapping, document = document, published = false})
    local bound = transaction.write(db, "folder trust", function(tx: sql.Transaction): transaction.Result
        local current = grants.read(tx, consent.grant_id)
        if not current or profile_grants.live(tx, current) then return transaction.failure("DENIED", "Folder trust requires active person consent") end
        local changed = store.change(tx, attempt, {change = "trust", facts = {trust_json = encoded}, evidence = {kind = "trust.recorded", detail = "consent " .. consent.grant_id}})
        return changed.ok and transaction.success(nil, false) or transaction.failure(changed.code or "STORAGE", changed.message or "Record folder trust")
    end)
    return not bound.ok and (bound.message or "Record folder trust") or nil
end
local function attempted(tx: sql.Transaction, attempt: string): (store.Row?, Trust?)
    local held = store.change(tx, attempt, {change = "trust", evidence = {kind = "trust.publishing", detail = "folder trust"}})
    local row = held.ok and store.row(tx, attempt) or nil
    local trusted = row and recorded(row) or nil
    local grant = trusted and grants.read(tx, trusted.grant_id) or nil
    if not trusted or not grant or grant.provenance.kind ~= "decision" or profile_grants.live(tx, grant) then return nil, nil end
    return row, trusted
end
local function mark(tx: sql.Transaction | sql.DB, attempt: string, row: store.Row, change: string, published: boolean): store.Result
    local encoded = marked(row, published)
    if not encoded then return {ok = false, code = "STORAGE", message = "Recorded folder trust is corrupt"} end
    return store.change(tx, attempt, {change = change, facts = {trust_json = encoded},
        evidence = {kind = published and "trust.may_publish" or "trust.unpublished", detail = "folder trust"}})
end
local ENDED = "Folder trust attempt or person consent is no longer active"
-- Writes trusted config while the attempt starts and consent stands; the record
-- says the file may hold trust before the write and corrects it after.
function M.publish(db: sql.DB, attempt: string, content: string, created: {[string]: boolean}): (string?, string?, boolean?)
    local intended = transaction.write(db, "folder trust", function(tx: sql.Transaction): transaction.Result
        local row = attempted(tx, attempt)
        if not row then return transaction.failure("DENIED", ENDED) end
        local changed = mark(tx, attempt, row, "trust", true)
        return changed.ok and transaction.success(nil, false) or transaction.failure(changed.code or "STORAGE", changed.message or "Record folder trust publication")
    end)
    if not intended.ok then return nil, intended.message or ENDED, false end
    local function unwritten(tx: sql.Transaction?, message: string): (string?, string?, boolean?)
        if tx then tx:rollback() end
        local row = store.row(db, attempt)
        local restored = row and mark(db, attempt, row, "trust_unwritten", false) or nil
        if not restored or not restored.ok then return nil, message .. "; the publication record could not be withdrawn", false end
        return nil, message, false
    end
    local tx, begin_error = db:begin()
    if not tx then return unwritten(nil, tostring(begin_error)) end
    local row, trusted = attempted(tx, attempt)
    if not row or not trusted then return unwritten(tx, ENDED) end
    local file = bounds.subpath(trusted.mapping.file)
    if not file then return unwritten(tx, "Invalid folder trust publication") end
    local written, write_error, uncertain = homes.publish_configuration(trusted.home, file, content, created, true)
    if not written then
        if not uncertain then return unwritten(tx, write_error or "Folder trust publication refused") end
        tx:rollback(); return nil, write_error, true
    end
    local committed, commit_error = tx:commit()
    if not committed or commit_error then tx:rollback(); return nil, "Commit folder trust publication: " .. tostring(commit_error), true end
    return written, nil, false
end
-- Removes trust from the config, then the attempt; a crash repeats it.
function M.clear(db: sql.DB, attempt: string): string?
    local row, row_error = store.row(db, attempt)
    if not row then return row_error or "attempt is not recorded" end
    local trusted, invalid = recorded(row)
    if not trusted then return invalid end
    if trusted.mapping.file and trusted.published ~= false then
        local file = bounds.subpath(trusted.mapping.file)
        if not file then return "Invalid recorded folder trust file" end
        local source, read_error = homes.read_isolated_configuration(trusted.home, file)
        if source or read_error then
            -- The CLI writes the file, so only the authored document, or an empty one, is kept.
            local content = trusted.document
            if not content then
                local authored, render_error = trust.render(trusted.mapping, nil, nil)
                if not authored then return render_error end
                content = authored
            end
            local written, write_error = homes.publish_configuration(trusted.home, file, content, {}, true)
            if not written then return write_error end
        end
    elseif not trusted.mapping.file and not bounds.line(trusted.mapping.flag, 128) then return "Invalid recorded folder trust mapping" end
    local cleared = store.transition(db, attempt, {change = "untrust", evidence = {kind = "trust.removed", detail = "folder trust ended with its attempt"}})
    return not cleared.ok and (cleared.message or "Remove folder trust") or nil
end
return M
