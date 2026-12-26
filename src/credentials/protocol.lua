-- MIT. What an attempt records of a credential it was given, and the owner's
-- reply that delivers it.
local bounds = require("bounds")
local formats = require("formats")
local M = {}
M.MAX_SECRET_BYTES = 8192
M.MAX_FILE_BYTES = 65536

type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown}

type Form = "environment" | "file"
-- One credential as the start selected it: the named source at one revision
-- and where its value goes. path is a login file's place in the home, present
-- whether the source had one. It never holds the value.
type Secret = {workspace_id: string, name: string, revision: integer, provider: string, form: Form, source_ref: string,
    destination: string, optional: boolean, path: string?, present: boolean?}
type Delivery = {format: formats.Format, value: string?, source_path: string?, source_digest: string?, write_back: boolean}

function M.secret(value: unknown): (Secret?, string?)
    local object = bounds.object(value)
    if not object then return nil, "credential must be an object" end
    local unknown_field = bounds.fields(object, {"workspace_id", "name", "revision", "provider", "form", "source_ref", "destination", "optional", "path", "present"})
    if unknown_field then return nil, "credential: " .. unknown_field end
    local workspace_id, name, provider = bounds.id(object.workspace_id), bounds.id(object.name), bounds.id(object.provider)
    local source_ref, revision, destination = bounds.id(object.source_ref), bounds.count(object.revision), bounds.text(object.destination, 512)
    local form: Form? = nil
    if object.form == "environment" then form = "environment" elseif object.form == "file" then form = "file" end
    if not workspace_id or not name or not provider or not source_ref or not revision or revision < 1 or not destination or not form
        or type(object.optional) ~= "boolean" or (form == "environment" and not destination:match("^[A-Z_][A-Z0-9_]*$")) then
        return nil, "credential fields are malformed"
    end
    local secret: Secret = {workspace_id = workspace_id, name = name, revision = revision, provider = provider, form = form, source_ref = source_ref,
        destination = destination, optional = object.optional == true}
    if form == "file" then
        secret.path = formats.path(object.path)
        if not secret.path or type(object.present) ~= "boolean" then return nil, "credential file is malformed" end
        secret.present = object.present == true
    end
    return secret, nil
end

-- delivery decodes the bytes of one credential; without a value an optional
-- one is absent.
function M.delivery(value: unknown, secret: Secret): (Delivery?, string?)
    local object = bounds.object(value)
    if not object then return nil, "credential delivery must be an object" end
    local unknown_field = bounds.fields(object, {"format", "value", "source_path", "source_digest", "write_back"})
    if unknown_field then return nil, "credential delivery: " .. unknown_field end
    local format, format_error = formats.decode(object.format)
    if not format then return nil, "credential format is invalid: " .. tostring(format_error) end
    if object.value == nil and not secret.optional then return nil, "a required credential has no value" end
    if secret.form == "environment" then
        local entered = bounds.text(object.value, M.MAX_SECRET_BYTES)
        if object.value ~= nil and (not entered or entered == "") then return nil, "credential value is invalid" end
        return {format = format, value = entered, write_back = false}, nil
    end
    local source_path, content = formats.path(object.source_path), bounds.text(object.value, M.MAX_FILE_BYTES)
    local source_digest = bounds.digest_hex(object.source_digest)
    if not source_path or not format.file or type(object.write_back) ~= "boolean" or (object.value ~= nil) ~= (content ~= nil and source_digest ~= nil) then
        return nil, "credential file delivery is malformed"
    end
    return {format = format, value = content, source_path = source_path, source_digest = source_digest, write_back = object.write_back == true}, nil
end
return M
