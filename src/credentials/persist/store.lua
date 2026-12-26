-- MIT. The workspace's named credential sources, the values a person entered
-- for them and the configuration files a person admitted. A source row says
-- where a secret comes from; it never holds one.
local sql = require("sql")
local env = require("env")
local crypto = require("crypto")
local base64 = require("base64")
local bounds = require("bounds")
local credential_protocol = require("credential_protocol")
local node_database = require("node_database")
local configuration_admission = require("configuration_admission")
local M = {}
type Row = {[string]: unknown}
type Reader = sql.DB | sql.Transaction
-- digest measures all the host said of the source when it was named.
type Source = {workspace_id: string, name: string, revision: integer, provider: string, form: credential_protocol.Form, source_ref: string,
    destination: string, optional: boolean, digest: string}

function M.open(): (sql.DB?, string?)
    return node_database.open()
end
local function decode(row: Row): (Source?, string?)
    local workspace_id, name, revision = bounds.id(row.workspace_id), bounds.id(row.name), bounds.count(row.revision)
    local provider, source_ref, destination = bounds.id(row.provider), bounds.id(row.source_ref), bounds.text(row.destination, 512)
    local form: credential_protocol.Form? = nil
    if row.form == "environment" then form = "environment" elseif row.form == "file" then form = "file" end
    if not workspace_id or not name or not revision or revision < 1 or not provider or not source_ref or not destination or not form then
        return nil, "credential source is corrupt"
    end
    return {workspace_id = workspace_id, name = name, revision = revision, provider = provider, form = form, source_ref = source_ref,
        destination = destination, optional = row.optional == 1, digest = tostring(row.digest)}, nil
end
function M.source(db: Reader, workspace_id: string, name: string): (Source?, string?)
    local rows, err = db:query("SELECT * FROM bee_secret_sources WHERE workspace_id = ? AND name = ?", {workspace_id, name})
    if err or not rows then return nil, "read credential source" end
    if #rows == 0 then return nil, nil end
    return decode(rows[1])
end
function M.sources(db: Reader, workspace_id: string, limit: integer): ({Source}?, string?)
    local rows, err = db:query("SELECT * FROM bee_secret_sources WHERE workspace_id = ? ORDER BY name LIMIT ?", {workspace_id, limit})
    if err or not rows then return nil, "read workspace credentials" end
    local found: {Source} = {}
    for index, row in ipairs(rows) do
        local source, problem = decode(row)
        if not source then return nil, problem end
        found[index] = source
    end
    return found, nil
end
-- save names a source, or replaces the one its name had with the next revision.
function M.save(tx: sql.Transaction, source: Source): string?
    local _, err = tx:execute([[INSERT INTO bee_secret_sources (workspace_id, name, revision, provider, form, source_ref, destination, optional, digest)
        VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?) ON CONFLICT(workspace_id, name) DO UPDATE SET revision = revision + 1, provider = excluded.provider, form = excluded.form,
        source_ref = excluded.source_ref, destination = excluded.destination, optional = excluded.optional, digest = excluded.digest]],
        {source.workspace_id, source.name, source.provider, source.form, source.source_ref, source.destination, source.optional and 1 or 0, source.digest})
    return err and "record credential source: " .. tostring(err) or nil
end
function M.configuration_admitted(db: sql.DB, workspace: string, provider: string, base_path: string, path: string, digest: string): (boolean?, string?)
    local rows, err = db:query("SELECT source_path, digest FROM bee_configuration_admissions WHERE workspace_id = ? AND provider = ? AND base_path = ?", {workspace, provider, base_path})
    if err or not rows then return nil, "Configuration setup could not read its saved approval." end
    return #rows == 1 and rows[1].source_path == path and rows[1].digest == digest, nil
end
-- The consent rows a configuration decision writes, inside its transaction.
function M.consent_rows(tx: sql.Transaction): configuration_admission.ConsentRows
    return {admit = function(workspace: string, provider: string, base_path: string, path: string, digest: string, approval: string): string?
        local _, err = tx:execute([[INSERT INTO bee_configuration_admissions (workspace_id, provider, base_path, source_path, digest, approval_id)
            VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(workspace_id, provider, base_path) DO UPDATE SET source_path = excluded.source_path,
            digest = excluded.digest, approval_id = excluded.approval_id]], {workspace, provider, base_path, path, digest, approval})
        return err and "STORAGE: Configuration setup could not save its approval: " .. tostring(err) or nil
    end}
end
-- A value a person entered belongs to the workspace it was entered in. It is
-- sealed with AES-GCM under the node's ENCRYPTION_KEY, bound to that workspace
-- and its source reference.
local function sealed_for(workspace: string, ref: string): string return workspace .. "\n" .. ref end
local function node_key(): (string?, string?)
    local hex, err = env.get("ENCRYPTION_KEY")
    if err or type(hex) ~= "string" or #hex ~= 64 or hex:find("[^0-9a-fA-F]") then return nil, "node encryption key is unavailable" end
    return (hex:gsub("%x%x", function(pair: string): string return string.char(tonumber(pair, 16) or 0) end)), nil
end

function M.entered_value(db: Reader, workspace: string, ref: string): (string?, string?)
    local rows, err = db:query("SELECT ciphertext FROM bee_secret_values WHERE workspace_id = ? AND source_ref = ?", {workspace, ref})
    if err or not rows then return nil, "read entered value" end
    if #rows == 0 then return nil, nil end
    local key, key_error = node_key()
    if not key then return nil, key_error end
    local sealed = type(rows[1].ciphertext) == "string" and base64.decode(rows[1].ciphertext) or nil
    local opened = sealed and crypto.decrypt.aes(sealed, key, sealed_for(workspace, ref)) or nil
    if type(opened) ~= "string" then return nil, "entered value cannot be opened with the node encryption key" end
    return opened, nil
end

function M.entered_present(db: Reader, workspace: string, ref: string): (boolean?, string?)
    local rows, err = db:query("SELECT 1 AS present FROM bee_secret_values WHERE workspace_id = ? AND source_ref = ?", {workspace, ref})
    if err or not rows then return nil, "read entered value" end
    return #rows == 1, nil
end

function M.put_entered_value(db: Reader, workspace: string, ref: string, secret: string): string?
    local key, key_error = node_key()
    if not key then return key_error end
    local sealed = crypto.encrypt.aes(secret, key, sealed_for(workspace, ref))
    local encoded = type(sealed) == "string" and base64.encode(sealed) or nil
    if not encoded then return "entered value could not be sealed" end
    local _, err = db:execute("INSERT INTO bee_secret_values (workspace_id, source_ref, ciphertext) VALUES (?, ?, ?) ON CONFLICT(workspace_id, source_ref) DO UPDATE SET ciphertext = excluded.ciphertext", {workspace, ref, encoded})
    if err then return "store entered value" end
    return nil
end

function M.clear_entered_value(db: Reader, workspace: string, ref: string): string?
    local _, err = db:execute("DELETE FROM bee_secret_values WHERE workspace_id = ? AND source_ref = ?", {workspace, ref})
    if err then return "clear entered value" end
    return nil
end

return M
