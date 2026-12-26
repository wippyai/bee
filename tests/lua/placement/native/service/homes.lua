-- SPDX-License-Identifier: MIT
-- Inject only filesystem outcomes. Admission state/evidence uses the real store.
local real = require("real")
local M = {publications = 0, creations = 0, configuration = ""}
M.login_destination = real.login_destination
M.login_replayed = real.login_replayed
M.retain_login = real.retain_login
M.write_protected = real.write_protected
-- Publication tests use synthetic home paths and must fail closed if a case
-- unexpectedly tries to project or inspect provider login state.
function M.read_provider_file(_: string, _: string): (string?, string?)
    return nil, "fixture has no provider home"
end
function M.project_attempt_login(_: string, _: unknown, _: string?, _: {[string]: boolean}?): (string?, string?)
    return nil, "fixture has no provider home"
end
M.attempt_key = real.attempt_key
M.session_key = real.session_key
function M.reset()
    M.publications = 0
    M.creations = 0
    M.configuration = ""
end
function M.create_attempt(key: string): (string?, string?)
    M.creations = M.creations + 1
    return "/fixture/attempt/" .. key, nil
end
function M.ensure_session(key: string): (string?, string?)
    return "/fixture/session/" .. key, nil
end
function M.os_path(path: string): (string?, string?) return path, nil end
function M.check_private_root(): string? return nil end
function M.owned_root(): string? return nil end
function M.read_configuration(_: string, _: string, _: string): (string?, string?)
    return nil, "fixture has no admitted configuration base"
end
function M.publish_configuration(home: string, path: string, content: string, created: {[string]: boolean}?, composed: boolean?): (string?, string?, boolean?)
    M.publications = M.publications + 1
    M.configuration = content
    return nil, "configuration published; durability requires inspection", true
end
return M
