-- MIT. Built-in gateway tools that one tool with an operation argument
-- carries. A folded name stays reserved, so nothing declares it again.
local M = {}
type Fold = {tool: string, operation: string}
local FOLDS: {[string]: Fold} = {
    session_close = {tool = "session_manage", operation = "close"},
    session_remove = {tool = "session_manage", operation = "remove"},
    session_rename = {tool = "session_manage", operation = "rename"},
    profile_get = {tool = "profile", operation = "get"},
    profile_list = {tool = "profile", operation = "list"},
    profile_put = {tool = "profile", operation = "put"},
    request_capability = {tool = "elevation", operation = "request"},
    capability_status = {tool = "elevation", operation = "status"},
    install_request = {tool = "hub_install", operation = "install"},
    uninstall_request = {tool = "hub_install", operation = "uninstall"},
    install_status = {tool = "hub_install", operation = "status"},
    publish_request = {tool = "hub_publish", operation = "publish"},
    publish_status = {tool = "hub_publish", operation = "status"},
}
-- The operations each carrier takes, in published order.
local OPERATIONS: {[string]: {string}} = {
    session_manage = {"close", "remove", "rename"},
    profile = {"get", "list", "put", "propose", "status"},
    elevation = {"request", "status"},
    hub_install = {"install", "uninstall", "status"},
    hub_publish = {"publish", "status"},
    workspace = {"list", "folder_add", "desktop_create", "desktop_rename", "desktop_workspace", "window_open", "window_move", "window_close"},
}
M.OPERATIONS = OPERATIONS

function M.fold(name: string): Fold?
    return FOLDS[name]
end

return M
