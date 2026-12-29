local M = {}
M.COMMAND_SECONDS = 3
M.HTTP_SECONDS = 2
M.MCP_SECONDS = 2
-- A PermissionRequest hook outlasts the host's ten-minute answer window.
M.PERMISSION_SECONDS = 650
return M
