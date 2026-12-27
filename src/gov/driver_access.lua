-- SPDX-License-Identifier: MIT
-- What a driver's entries give it: the bindings and login formats it installs,
-- and what it reads in the person's home folder.
local bounds = require("bounds")
local entry_facts = require("entry_facts")
local driver_resolver = require("driver_resolver")
local cred_format = require("cred_format")

local M = {}

type Object = {[string]: unknown}
type Refusal = entry_facts.Refusal
type DriverLogin = {provider: string, format: string, path: string}

function M.bindings(entries: {Object}): ({string}?, string?)
    local bindings = driver_resolver.driver_refs(entries)
    if #bindings > 64 then return nil, "approved driver bindings exceed their bound" end
    return bindings, nil
end

function M.logins(entries: {Object}): ({DriverLogin}?, string?)
    local logins: {DriverLogin} = {}
    local seen: {[string]: boolean} = {}
    for _, e in ipairs(entries) do
        local meta = bounds.object(e.meta)
        if meta and meta.type == "bee.credential_format" then
            local id, prov = bounds.id(e.id), bounds.id(meta.provider)
            local dec = cred_format.decode(e.data)
            local path = dec and dec.file and dec.file.path or nil
            if e.kind ~= "registry.entry" or not id or not prov or not path or seen[prov] then
                return nil, "approved driver login format is invalid"
            end
            seen[prov] = true
            logins[#logins + 1] = {provider = prov, format = id, path = path}
        end
    end
    table.sort(logins, function(a: DriverLogin, b: DriverLogin): boolean return a.provider < b.provider end)
    return logins, nil
end

-- reads is what a driver reads in the person's home folder: the login
-- its credential format names and the hook files its CLI writes. Both lie under
-- the provider home its CLI descriptor declares and reach no other provider's
-- login. logins are the login files the host's own formats name.
function M.reads(entries: {Object}, logins: {string}): ({string}?, Refusal?)
    local homes: {[string]: {string}} = {}
    local wanted: {{id: string, provider: string, path: string, words: string}} = {}
    for _, e in ipairs(entries) do
        local meta, data = bounds.object(e.meta) or {}, bounds.object(e.data) or {}
        local id = tostring(e.id)
        if meta.type == "bee.driver.cli_descriptor" then
            local provider, home = tostring(data.provider), bounds.object(data.provider_home) or {}
            local named: {unknown} = {home.directory}
            for _, raw in ipairs(bounds.array(home.extra_variables or {}, 8) or {}) do named[#named + 1] = (bounds.object(raw) or {}).directory end
            homes[provider] = homes[provider] or {}
            for _, raw in pairs(named) do
                local directory = cred_format.path(raw)
                if not directory then return nil, entry_facts.refusal("DRIVER_INVALID", id, "provider home directory is not a folder under the person's home") end
                table.insert(homes[provider], directory)
            end
            for _, raw in ipairs(bounds.array(data.hook_files or {}, 8) or {}) do
                wanted[#wanted + 1] = {id = id, provider = provider, path = tostring(raw), words = "hook files under ~/" .. tostring(raw)}
            end
        elseif meta.type == "bee.credential_format" then
            local format = cred_format.decode(data)
            local path = format and format.file and format.file.path or nil
            if path then wanted[#wanted + 1] = {id = id, provider = tostring(meta.provider), path = path, words = "the login ~/" .. path} end
        end
    end
    local reads: {string} = {}
    for _, item in ipairs(wanted) do
        local under = false
        for _, directory in ipairs(homes[item.provider] or {}) do
            if item.path:sub(1, #directory + 1) == directory .. "/" then under = true end
        end
        if not under or cred_format.path(item.path) ~= item.path then
            return nil, entry_facts.refusal("AUTHORITY_DENIED", item.id, "driver reads " .. item.path .. ", outside the provider home its CLI descriptor declares",
                "keep it under provider_home.directory of the driver's CLI descriptor")
        end
        for _, login in ipairs(logins) do
            if login == item.path or login:sub(1, #item.path + 1) == item.path .. "/" then
                return nil, entry_facts.refusal("AUTHORITY_DENIED", item.id, "driver reads " .. login .. ", the login of another provider", "name the driver's own files")
            end
        end
        reads[#reads + 1] = item.words
    end
    table.sort(reads)
    return reads, nil
end

return M
