-- MIT. The folders agents may work in on this machine: the roots the host
-- admits, each with the widest access it allows, and the names each workspace
-- gives folders under them. A name is where a start looks a folder up; what a
-- started agent holds is its own grant, which names the folder itself.
local registry = require("registry")
local env = require("env")
local system = require("system")
local sql = require("sql")
local bounds = require("bounds")
local private_check = require("private_check")
local M = {}
M.ROOTS = "bee.node:folder_roots"
M.MAX_ROOTS = 64
M.MAX_NAMES = 128
type Access = "read" | "write"
type Folder = {root_ref: string, subpath: string, access: Access}
type Named = {workspace_id: string, name: string, root_ref: string, subpath: string, access: Access}
type Store = sql.DB | sql.Transaction
local PROJECT_ROOT = "bee.env:project_root"
-- The host's session store is the placement root, named whole under this one
-- name: placement gives an attempt only the home of its own session in it.
M.SESSION_STORE_REF = "bee.placement.native.env:root_ref"
M.SESSION_STORE_NAME = "session"
local function access_of(value: unknown): Access?
    if value == "read" then return "read" end
    if value == "write" then return "write" end
    return nil
end
-- roots reads the fs.directory entries the host admits, by reference.
function M.roots(): ({[string]: Access}?, string?)
    local entry, err = registry.get(M.ROOTS)
    if err or not entry then return nil, "admitted folder roots are unavailable" end
    local data = bounds.object(entry.data)
    local rows = data and bounds.array(data.roots, M.MAX_ROOTS)
    if not data or not rows or bounds.fields(data, {"roots"}) then return nil, "admitted folder roots are malformed" end
    local roots: {[string]: Access} = {}
    for index, raw in ipairs(rows) do
        local item = bounds.object(raw)
        local root_ref, access = item and bounds.id(item.root_ref), item and access_of(item.access)
        if not item or not root_ref or not access or roots[root_ref] or bounds.fields(item, {"root_ref", "access"}) then
            return nil, "admitted folder roots[" .. tostring(index) .. "] is malformed or repeated"
        end
        roots[root_ref] = access
    end
    return roots, nil
end
-- plain is an absolute directory without dot segments, as every root an
-- agent's folder lies under must be.
local function plain(directory: string): string?
    if directory:sub(1, 1) ~= "/" or directory:find("%c") then return nil end
    for part in directory:gmatch("[^/]+") do if part == "." or part == ".." then return nil end end
    local trimmed = directory:gsub("/+$", "")
    return trimmed == "" and "/" or trimmed
end
local function resolve_directory(directory: string, root_ref: string): (string?, string?)
    local variable, rest = directory:match("^%${env:([^}]+)}(.*)$")
    if variable then
        local value, env_error = env.get(variable)
        if env_error or type(value) ~= "string" or value == "" then
            return nil, "folder root " .. root_ref .. " names an unset variable " .. variable
        end
        directory = value .. rest
    end
    if directory:find("%${") then return nil, "folder root " .. root_ref .. " has an unresolved placeholder" end
    -- The folder a person gives the node names its whole path, below "/".
    local given = root_ref == PROJECT_ROOT
    if not given and not directory:find("^/") then
        local cwd, cwd_error = system.process.cwd()
        if cwd_error or type(cwd) ~= "string" or cwd == "" then
            return nil, "folder root " .. root_ref .. " is relative and the working directory is unavailable"
        end
        directory = directory == "." and cwd or cwd .. "/" .. directory:gsub("^%./", "")
    end
    local root = plain(directory)
    if not root or (given and root == "/") then return nil, "folder root " .. root_ref .. " must be a non-root absolute directory without traversal" end
    return root, nil
end
function M.directory(root_ref: string): (string?, string?)
    local entry, err = registry.get(root_ref)
    if err or not entry then return nil, "folder root " .. root_ref .. " is not in the registry" end
    if entry.kind ~= "fs.directory" then return nil, "folder root " .. root_ref .. " is not a directory" end
    local data = bounds.object(entry.data)
    local directory = data and bounds.text(data.directory)
    if not directory or directory == "" then return nil, "folder root " .. root_ref .. " has no directory" end
    return resolve_directory(directory, root_ref)
end
-- admit is why the host refuses a folder root for an access, or its
-- directory. Every use of a granted folder asks again.
function M.admit(root_ref: string, access: Access): (string?, string?, string?)
    local roots, roots_error = M.roots()
    if not roots then return nil, "UNAVAILABLE", roots_error end
    local ceiling = roots[root_ref]
    if not ceiling then return nil, "FORBIDDEN", "folder root " .. root_ref .. " is not admitted on this host" end
    if access == "write" and ceiling ~= "write" then return nil, "FORBIDDEN", "folder root " .. root_ref .. " is admitted read-only on this host" end
    local directory, directory_error = M.directory(root_ref)
    if not directory then return nil, "INVALID", directory_error end
    return directory, nil, nil
end
local function decode(raw: unknown): Named?
    local row = bounds.object(raw)
    local workspace, name, root = row and bounds.id(row.workspace_id), row and bounds.id(row.name), row and bounds.id(row.root_ref)
    local subpath, access = row and bounds.subpath(row.subpath), row and access_of(row.access)
    if not workspace or not name or not root or not subpath or not access then return nil end
    return {workspace_id = workspace, name = name, root_ref = root, subpath = subpath, access = access}
end
-- names lists what one workspace calls its folders, in name order.
function M.names(db: Store, workspace: string): ({Named}?, string?)
    local rows, err = db:query("SELECT * FROM bee_node_folders WHERE workspace_id = ? ORDER BY name LIMIT ?", {workspace, M.MAX_NAMES})
    if err or not rows then return nil, "read workspace folders" end
    local found: {Named} = {}
    for index, raw in ipairs(rows) do
        local named = decode(raw)
        if not named then return nil, "a workspace folder name is corrupt" end
        found[index] = named
    end
    return found, nil
end
-- store_root reports whether a root is the host's session store.
local function store_root(root_ref: string): boolean
    local linked = registry.get(M.SESSION_STORE_REF)
    local store = linked and bounds.object(linked.data) or nil
    return store ~= nil and store.resource_ref == root_ref
end
-- define gives a folder of a workspace its name, or the name another folder.
-- Agents that already run keep the folder they were granted.
function M.define(db: Store, named: Named): (string?, string?)
    if bounds.subpath(named.subpath) ~= named.subpath then return "INVALID", "folder " .. named.name .. " must be a plain path inside its root" end
    local directory, code, refused = M.admit(named.root_ref, named.access)
    if not directory then return code, refused end
    if not (store_root(named.root_ref) and named.name == M.SESSION_STORE_NAME and named.subpath == "") then
        local private = private_check.inside(named.subpath == "" and directory or directory .. "/" .. named.subpath)
        if private then return "DENIED", "folder " .. named.name .. ": " .. private end
    end
    local _, err = db:execute([[INSERT INTO bee_node_folders (workspace_id, name, root_ref, subpath, access) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(workspace_id, name) DO UPDATE SET root_ref = excluded.root_ref, subpath = excluded.subpath, access = excluded.access]],
        {named.workspace_id, named.name, named.root_ref, named.subpath, named.access})
    if err then return "STORAGE", "record folder name " .. named.name end
    return nil, nil
end
-- find answers with the folder a name stands for, narrowed to the access and
-- the subpath asked for, while the host admits it.
function M.find(db: Store, workspace: string, name: string, access: Access, subpath: string?): (Folder?, string?, string?)
    local rows, err = db:query("SELECT * FROM bee_node_folders WHERE workspace_id = ? AND name = ?", {workspace, name})
    if err or not rows then return nil, "STORAGE", "read workspace folder " .. name end
    if #rows == 0 then return nil, "NOT_FOUND", "workspace " .. workspace .. " has no folder named " .. name end
    local named = decode(rows[1])
    if not named then return nil, "STORAGE", "workspace folder " .. name .. " is corrupt" end
    if access == "write" and named.access ~= "write" then return nil, "FORBIDDEN", "folder " .. name .. " allows read only" end
    local chosen = subpath == nil and named.subpath or bounds.subpath(subpath)
    if not chosen or (subpath ~= nil and chosen ~= subpath) then return nil, "INVALID", "the path inside folder " .. name .. " must be plain" end
    if named.subpath ~= "" and chosen ~= named.subpath and chosen:sub(1, #named.subpath + 1) ~= named.subpath .. "/" then
        return nil, "DENIED", "the path is outside folder " .. name
    end
    local directory, code, refused = M.admit(named.root_ref, access)
    if not directory then return nil, code, refused end
    -- A name other than the session store's own never answers with the store.
    if store_root(named.root_ref) and not (name == M.SESSION_STORE_NAME and chosen == "") then
        return nil, "DENIED", "folder " .. name .. ": the folder is Bee's private state"
    end
    return {root_ref = named.root_ref, subpath = chosen, access = access}, nil, nil
end
return M
