-- SPDX-License-Identifier: MIT
-- Adds the store of raw failure causes to the registry at boot. The runtime
-- opens a database while it loads its entry, so a declared entry would make
-- the node's boot depend on the file; this change is the only thing an
-- unusable file fails. The file is made first, through the owner-only volume.
local sql = require("sql")
local fs = require("fs")
local env = require("env")
local registry = require("registry")
local logger = require("logger")
local store = require("store")

local DIRECTORY = "bee:diagnostics_dir"
local OVERLAY = "bee.diagnostics:ring"
local FILE = "diagnostics.db"

local function attach(): boolean
    if sql.get(store.RESOURCE) then return true end
    local volume = fs.get(store.FILES)
    if not volume then return false end
    if not volume:exists(FILE) and not volume:writefile(FILE, "", "wx") then return false end
    local directory = env.get(DIRECTORY)
    if type(directory) ~= "string" or directory == "" then return false end
    local overlay = registry.overlay(OVERLAY)
    if not overlay then return false end
    local changes = overlay:changes()
    changes:create({id = store.RESOURCE, kind = "db.sql.sqlite",
        meta = {comment = "Raw failure causes, kept for the person at the node"},
        data = {file = directory .. "/" .. FILE, lifecycle = {auto_start = true}}})
    local _, apply_error = changes:apply()
    return apply_error == nil
end

local function run(): {status: string, message: string}
    if attach() then return {status = "success", message = "The store of failure causes is ready"} end
    logger:warn("Diagnostics are unavailable: the failure store cannot be used")
    return {status = "success", message = "Diagnostics are unavailable"}
end

return {run = run}
