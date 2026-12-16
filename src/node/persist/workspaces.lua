-- MIT. The node's workspaces, its desktops and the app instances each desktop
-- runs. A workspace is a folder on this machine; the folder the node runs in
-- is always one. Desktops are one set per node; each works in one workspace,
-- which the apps opened on it start in. Instances are kept so the node
-- reopens its desktops' apps when it starts.
local sql = require("sql")
local uuid = require("uuid")
local time = require("time")
local json = require("json")
local alias_retirements = require("alias_retirements")
type Alias = alias_retirements.Alias

type Desktop = {id: string, workspace_id: string, title: string}
-- An agent's request names the agent (opener) and its key.
type Request = {opener: string, key: string}
type Workspace = {id: string, path: string, label: string}
-- workspace_id is the workspace an instance was opened in.
type Instance = {id: string, desktop_id: string, workspace_id: string, app: string, args: {[string]: unknown}, request: Request?}

local M = {}
M.DB = "bee:db"

local function open(): (sql.DB?, string?)
    local db, err = sql.get(M.DB)
    if not db then return nil, "node database: " .. tostring(err) end
    return db, nil
end

local function now(): string
    return time.now():format_rfc3339()
end

-- identity mints a workspace's canonical identity: a UUIDv7 as 32 lowercase
-- hex digits, the form app principals, sessions and governance carry.
local function identity(): string
    local value = tostring(uuid.v7()):gsub("%-", "")
    return value
end

-- label_of is the last element of path.
function M.label_of(path: string): string
    return path:match("([^/\\]+)[/\\]*$") or path
end

-- normalize collapses repeated separators and "." and ".." segments and drops
-- a trailing separator, so one folder has one workspace path.
function M.normalize(path: string): string
    local separator = path:find("\\", 1, true) and not path:find("/", 1, true) and "\\" or "/"
    local prefix = ""
    local rest = path
    if path:match("^%a:[/\\]") then prefix, rest = path:sub(1, 2), path:sub(3)
    elseif path:sub(1, 2) == "\\\\" then prefix, rest = "\\\\", path:sub(3) end
    local parts: {string} = {}
    for part in rest:gmatch("[^/\\]+") do
        if part == ".." then
            if #parts > 0 then table.remove(parts) end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    if prefix == "\\\\" then return prefix .. table.concat(parts, separator) end
    return prefix .. separator .. table.concat(parts, separator)
end

-- absolute reports whether path is absolute on this or a Windows machine.
function M.absolute(path: string): boolean
    return path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil or path:sub(1, 2) == "\\\\"
end

-- list returns the workspaces, oldest first.
function M.list(): ({Workspace}?, string?)
    local db, err = open()
    if not db then return nil, err end
    local rows, query_err = db:query("SELECT id, path, label FROM bee_node_workspaces ORDER BY created_at, id")
    db:release()
    if not rows then return nil, tostring(query_err) end
    local workspaces: {Workspace} = {}
    for _, row in ipairs(rows) do
        workspaces[#workspaces + 1] = {id = tostring(row.id), path = tostring(row.path), label = tostring(row.label)}
    end
    return workspaces, nil
end

-- desktops returns the node's desktops, oldest first.
function M.desktops(): ({Desktop}?, string?)
    local db, err = open()
    if not db then return nil, err end
    local rows, query_err = db:query("SELECT id, workspace_id, title FROM bee_node_desktops ORDER BY created_at, id")
    db:release()
    if not rows then return nil, tostring(query_err) end
    local found: {Desktop} = {}
    for _, row in ipairs(rows) do
        found[#found + 1] = {id = tostring(row.id), workspace_id = tostring(row.workspace_id), title = tostring(row.title)}
    end
    return found, nil
end

-- ensure returns the workspace at the normalized path, adding it labelled
-- label (or by its folder name) when the node has none there.
function M.ensure(given: string, label: string?): (Workspace?, string?)
    local path = M.normalize(given)
    local db, err = open()
    if not db then return nil, err end
    local _, insert_err = db:execute(
        "INSERT INTO bee_node_workspaces (id, path, label, created_at) VALUES (?, ?, ?, ?) ON CONFLICT(path) DO NOTHING",
        {identity(), path, label or M.label_of(path), now()})
    if insert_err then db:release(); return nil, tostring(insert_err) end
    local rows, query_err = db:query("SELECT id, path, label FROM bee_node_workspaces WHERE path = ?", {path})
    db:release()
    if not rows or not rows[1] then return nil, tostring(query_err or "workspace not stored") end
    return {id = tostring(rows[1].id), path = tostring(rows[1].path), label = tostring(rows[1].label)}, nil
end

-- HOME names the setting that records which workspace is the folder's own.
local HOME = "home_workspace"

local function row_of(rows: {any}?): Workspace?
    local row = rows and rows[1]
    if not row then return nil end
    return {id = tostring(row.id), path = tostring(row.path), label = tostring(row.label)}
end

-- follow returns the folder's own workspace at the folder's normalized path.
-- The folder's workspace is recorded once: the workspace at its path, else
-- the first workspace its state holds, else a new one. A moved folder takes
-- that workspace along, with the sessions, profiles and applications kept in
-- it.
function M.follow(given: string): (Workspace?, string?)
    local path = M.normalize(given)
    local db, err = open()
    if not db then return nil, err end
    local tx, begin_err = db:begin()
    if not tx then db:release(); return nil, tostring(begin_err) end
    local function fail(message: string): (Workspace?, string?)
        tx:rollback()
        db:release()
        return nil, message
    end
    local recorded, recorded_err = tx:query("SELECT w.id, w.path, w.label FROM bee_node_settings s JOIN bee_node_workspaces w ON w.id = s.value WHERE s.key = ?", {HOME})
    if not recorded then return fail(tostring(recorded_err)) end
    local home = row_of(recorded)
    if not home then
        local at, at_err = tx:query("SELECT id, path, label FROM bee_node_workspaces WHERE path = ?", {path})
        if not at then return fail(tostring(at_err)) end
        home = row_of(at)
        if not home then
            local first, first_err = tx:query("SELECT id, path, label FROM bee_node_workspaces ORDER BY created_at, id LIMIT 1")
            if not first then return fail(tostring(first_err)) end
            home = row_of(first)
        end
        if not home then
            home = {id = identity(), path = path, label = M.label_of(path)}
            local _, insert_err = tx:execute("INSERT INTO bee_node_workspaces (id, path, label, created_at) VALUES (?, ?, ?, ?)", {home.id, home.path, home.label, now()})
            if insert_err then return fail(tostring(insert_err)) end
        end
        local _, record_err = tx:execute("INSERT INTO bee_node_settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", {HOME, home.id})
        if record_err then return fail(tostring(record_err)) end
    end
    if home.path ~= path then
        local held, held_err = tx:query("SELECT id FROM bee_node_workspaces WHERE path = ?", {path})
        if not held then return fail(tostring(held_err)) end
        if held[1] then
            return fail("this folder moved to " .. path .. ", which Bee already keeps as another workspace; remove that workspace in Bee to open this folder here")
        end
        local _, move_err = tx:execute("UPDATE bee_node_workspaces SET path = ? WHERE id = ?", {path, home.id})
        if move_err then return fail(tostring(move_err)) end
        home.path = path
    end
    local committed, commit_err = tx:commit()
    db:release()
    if not committed then return nil, tostring(commit_err) end
    return home, nil
end

-- workspace returns the workspace id.
function M.workspace(id: string): (Workspace?, string?)
    local db, err = open()
    if not db then return nil, err end
    local rows, query_err = db:query("SELECT id, path, label FROM bee_node_workspaces WHERE id = ?", {id})
    db:release()
    if not rows then return nil, tostring(query_err) end
    if not rows[1] then return nil, "no workspace " .. id end
    return {id = tostring(rows[1].id), path = tostring(rows[1].path), label = tostring(rows[1].label)}, nil
end

-- remove_workspace deletes workspace id.
function M.remove_workspace(id: string): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local _, exec_err = db:execute("DELETE FROM bee_node_workspaces WHERE id = ?", {id})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    return true, nil
end

-- desktop returns the desktop id.
function M.desktop(id: string): (Desktop?, string?)
    local db, err = open()
    if not db then return nil, err end
    local rows, query_err = db:query("SELECT id, workspace_id, title FROM bee_node_desktops WHERE id = ?", {id})
    db:release()
    if not rows then return nil, tostring(query_err) end
    if not rows[1] then return nil, "no desktop " .. id end
    return {id = tostring(rows[1].id), workspace_id = tostring(rows[1].workspace_id), title = tostring(rows[1].title)}, nil
end

-- create_desktop adds a desktop working in workspace_id, titled title or
-- with the first desktop number no desktop uses. A desktop an agent's request
-- already made is returned as it is, with existing set.
function M.create_desktop(workspace_id: string, title: string?, request: Request?): (Desktop?, string?, boolean?)
    local db, err = open()
    if not db then return nil, err end
    if request then
        local rows, query_err = db:query("SELECT id, workspace_id, title FROM bee_node_desktops WHERE opener = ? AND request = ?",
            {request.opener, request.key})
        if not rows then db:release(); return nil, tostring(query_err) end
        if rows[1] then
            db:release()
            return {id = tostring(rows[1].id), workspace_id = tostring(rows[1].workspace_id), title = tostring(rows[1].title)}, nil, true
        end
    end
    local titles, titles_err = db:query("SELECT title FROM bee_node_desktops")
    if not titles then db:release(); return nil, tostring(titles_err) end
    local name = title
    if not name or name == "" then
        local taken: {[string]: boolean} = {}
        for _, row in ipairs(titles) do taken[tostring(row.title)] = true end
        local number = 1
        while taken["Desktop " .. tostring(number)] do number = number + 1 end
        name = "Desktop " .. tostring(number)
    end
    local id = tostring(uuid.v7())
    local _, insert_err = db:execute("INSERT INTO bee_node_desktops (id, workspace_id, title, created_at, opener, request) VALUES (?, ?, ?, ?, ?, ?)",
        {id, workspace_id, name, now(), request and request.opener or sql.NULL, request and request.key or sql.NULL})
    db:release()
    if insert_err then return nil, tostring(insert_err) end
    return {id = id, workspace_id = workspace_id, title = name}, nil, false
end

-- use_workspace makes desktop id work in workspace_id.
function M.use_workspace(id: string, workspace_id: string): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local _, exec_err = db:execute("UPDATE bee_node_desktops SET workspace_id = ? WHERE id = ?", {workspace_id, id})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    return true, nil
end

function M.rename_desktop(id: string, title: string): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local _, exec_err = db:execute("UPDATE bee_node_desktops SET title = ? WHERE id = ?", {title, id})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    return true, nil
end

-- remove_desktop deletes desktop id and the instances it holds.
function M.remove_desktop(id: string): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local _, instances_err = db:execute("DELETE FROM bee_node_instances WHERE desktop_id = ?", {id})
    if instances_err then db:release(); return false, tostring(instances_err) end
    local _, exec_err = db:execute("DELETE FROM bee_node_desktops WHERE id = ?", {id})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    return true, nil
end

-- keep records an app instance on its desktop.
function M.keep(instance: Instance): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local encoded, encode_err = json.encode(instance.args)
    if not encoded then db:release(); return false, tostring(encode_err) end
    local request = instance.request
    local _, exec_err = db:execute("INSERT INTO bee_node_instances (id, desktop_id, workspace_id, app, args, created_at, opener, request) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        {instance.id, instance.desktop_id, instance.workspace_id, instance.app, encoded, now(), request and request.opener or sql.NULL, request and request.key or sql.NULL})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    return true, nil
end

-- remember replaces the arguments kept with instance id, which carry the
-- checkpoint the node gives the app back when it reopens it.
function M.remember(id: string, args: {[string]: unknown}): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local encoded, encode_err = json.encode(args)
    if not encoded then db:release(); return false, tostring(encode_err) end
    local result, exec_err = db:execute("UPDATE bee_node_instances SET args = ? WHERE id = ?", {encoded, id})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    if not result or result.rows_affected ~= 1 then return false, "instance " .. id .. " is not kept" end
    return true, nil
end

-- move_instance puts instance id on desktop_id.
function M.move_instance(id: string, desktop_id: string): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local _, exec_err = db:execute("UPDATE bee_node_instances SET desktop_id = ? WHERE id = ?", {desktop_id, id})
    db:release()
    if exec_err then return false, tostring(exec_err) end
    return true, nil
end

local function end_instance(id: string?, alias: Alias?): (boolean, string?)
    local db, err = open()
    if not db then return false, err end
    local tx, begin_error = db:begin({isolation = sql.isolation.SERIALIZABLE})
    if not tx then db:release(); return false, tostring(begin_error) end
    local problem = alias and alias_retirements.enqueue(tx, alias) or nil
    if not problem and id then
        local _, delete_error = tx:execute("DELETE FROM bee_node_instances WHERE id = ?", {id})
        if delete_error then problem = tostring(delete_error) end
    end
    if problem then tx:rollback(); db:release(); return false, problem end
    local committed, commit_error = tx:commit()
    if not committed then tx:rollback() end
    db:release()
    if not committed then return false, tostring(commit_error) end
    return true, nil
end
function M.forget(id: string, alias: Alias?): (boolean, string?)
    return end_instance(id, alias)
end
function M.retire(alias: Alias): (boolean, string?)
    return end_instance(nil, alias)
end

-- instances returns the kept app instances, oldest first.
function M.instances(): ({Instance}?, string?)
    local db, err = open()
    if not db then return nil, err end
    local rows, query_err = db:query("SELECT id, desktop_id, workspace_id, app, args, opener, request FROM bee_node_instances ORDER BY created_at, id")
    db:release()
    if not rows then return nil, tostring(query_err) end
    local found: {Instance} = {}
    for _, row in ipairs(rows) do
        local decoded: unknown = json.decode(tostring(row.args))
        local args: {[string]: unknown} = {}
        if type(decoded) == "table" then args = decoded end
        local request: Request? = nil
        if type(row.opener) == "string" and type(row.request) == "string" then request = {opener = row.opener, key = row.request} end
        found[#found + 1] = {id = tostring(row.id), desktop_id = tostring(row.desktop_id), workspace_id = tostring(row.workspace_id),
            app = tostring(row.app), args = args, request = request}
    end
    return found, nil
end

return M
