-- SPDX-License-Identifier: MIT
-- Destination authoring guide: index, focused sections, worked starter
-- example, and human delivery steps.
local json = require("json")
local admission = require("admission")

local M = {}

type Object = {[string]: unknown}

local STARTER_EXAMPLE: {Object} = {
    {
        id = "app.hello:app", kind = "process.lua",
        meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "Hello", revision = "1",
            instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
        }},
        data = {source = "local tty = require('tty')\nlocal function main() tty.start() end\nreturn {main = main}", method = "main", modules = {"tty"}},
    },
}

local SECTIONS: {[string]: {title: string, body: string}} = {
    overview = {
        title = "Overlay authoring overview",
        body = "Create a caller-owned overlay with overlay(create), write entries.json and Lua files with put/append, "
            .. "freeze it with overlay(freeze), verify admission with delivery(preflight), and propose installation with delivery(request). "
            .. "The person reviews and approves in Needs you; Bee reconciles the approved version into the workspace.",
    },
    applications = {
        title = "Application entries and namespaces",
        body = "Place all entries under app.<overlay> and its child namespaces. Declare one process.lua entry with meta.type bee.application, "
            .. "meta.application (api_version, lifetime: view, title, revision, instance_policy, menus), and optional capabilities list. "
            .. "Never declare meta.command, meta.application.role, security.actor, security.groups, or lifecycle.auto_start.",
    },
    capabilities = {
        title = "App capabilities and dedicated SQLite databases",
        body = "List {capability, parameters, reason} in meta.application.capabilities (read docs/app_capabilities). "
            .. "Use app.database for a dedicated per-app SQLite database; migrations (meta.type: migration) target that database name "
            .. "and run via wippy/migration strictly scoped to that database.",
    },
    drivers = {
        title = "Agent CLI drivers",
        body = "Name a driver overlay driver.<name> with entries under bee.driver.<name>.binding, .descriptor, .profiles, .security, .types, .credentials. "
            .. "Launch policies name exact executables instead of executable_env, and credentials declare bee.credential_format with write_back: false.",
    },
    tests = {
        title = "Application tests",
        body = "Declare function.lua entries with meta.type test and run them after installation via the tests tool (list, run, status). "
            .. "Tests run inside the node as the application under its exact approved scope.",
    },
    shapes = {
        title = "Configuration field shapes",
        body = "List fields (" .. (function(): string
            local names: {string} = {}
            for k in pairs(admission.CONFIG_LISTS["function.lua"] or {}) do names[#names + 1] = k end
            table.sort(names)
            return table.concat(names, ", ")
        end)() .. ") must be non-empty JSON arrays; object fields (imports, security, pool) must be non-empty JSON objects; omit empty fields.",
    },
}

function M.delivery_steps(slot_name: string?): ({string}, string)
    local is_driver = type(slot_name) == "string" and (slot_name :: string):sub(1, 7) == "driver."
    local opening = is_driver and "Agents" or "Start -> Apps"
    return {
        "the person reviews and approves the installation in Needs you",
        "Bee reconciles the approved version and opens it in " .. opening,
    }, opening
end

function M.read(section: string?, include_example: boolean?): Object
    if section then
        local found = SECTIONS[section]
        if not found then
            local keys: {string} = {}
            for k in pairs(SECTIONS) do keys[#keys + 1] = k end
            table.sort(keys)
            return {error = "unknown section " .. section, sections = keys}
        end
        local out: Object = {section = section, title = found.title, body = found.body}
        if include_example then out.example = json.encode(STARTER_EXAMPLE) end
        return out
    end
    local index: {Object} = {}
    local keys: {string} = {}
    for k in pairs(SECTIONS) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do index[#index + 1] = {id = k, title = SECTIONS[k].title} end
    local out: Object = {sections = index, note = "Pass section=<id> to read one section, or include_example=true for starter entries.json."}
    if include_example then out.example = json.encode(STARTER_EXAMPLE) end
    return out
end

return M
