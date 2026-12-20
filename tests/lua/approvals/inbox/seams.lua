-- SPDX-License-Identifier: MIT
-- A window spawned with the ctx key bee.test.inbox.review holds its first
-- detail draw for that controller and reports each decision to it. A window
-- spawned with bee.test.inbox.sync holds each sync for that controller. A window
-- spawned with bee.test.settings.area offers that one area in the edit form.
-- A window spawned with bee.test.inbox.discover holds each discovery of the
-- hive's workspaces for that controller, released per node on
-- bee.test.inbox.discovered/<node> ("*" for the whole hive). A window spawned
-- with bee.test.inbox.hive reads the cluster's members from the data of that
-- registry entry.
local ctx = require("ctx")
local process = require("process")
local registry = require("registry")
local held = false
return {
    ["bee.approvals.inbox.app.draw"] = function(payload: unknown?): unknown
        local controller = ctx.get("bee.test.inbox.review")
        if held or type(controller) ~= "string" or type(payload) ~= "table" or payload.detail ~= true then return nil end
        held = true
        return {controller = controller, report = "bee.test.inbox.review", release = "bee.test.inbox.display", payload = {}}
    end,
    ["bee.approvals.inbox.app.refresh"] = function(): unknown
        local controller = ctx.get("bee.test.inbox.sync")
        if type(controller) ~= "string" then return nil end
        return {controller = controller, report = "bee.test.inbox.sync", release = "bee.test.inbox.synced", payload = {}}
    end,
    ["bee.approvals.inbox.app.discover"] = function(payload: unknown?): unknown
        local controller = ctx.get("bee.test.inbox.discover")
        if type(controller) ~= "string" then return nil end
        local node = type(payload) == "table" and type(payload.node) == "string" and payload.node or "*"
        return {controller = controller, report = "bee.test.inbox.discovering", release = "bee.test.inbox.discovered/" .. node, payload = {node = node}}
    end,
    ["bee.node.machines.members"] = function(): unknown
        local hive = ctx.get("bee.test.inbox.hive")
        if type(hive) == "string" then
            local entry, problem = registry.get(hive)
            if not entry then error("test hive " .. hive .. ": " .. tostring(problem)) end
            return (entry.data :: {members: unknown}).members
        end
        local fixture = registry.get("bee.tests.node:remote_members_fixture")
        if fixture then return (fixture.data :: {members: unknown}).members end
        local binding = ctx.get("bee.gateway.binding")
        if type(binding) == "table" and binding.thread_id == "rw-remote-dispatch-thread" then
            return {
                {id = "known-remote-1", meta = {["bee.machine"] = "m-remote", ["bee.machine_name"] = "Remote"}},
                {id = "display-client-1", meta = {["bee.role"] = "client", ["bee.machine"] = "m-disp", ["bee.machine_name"] = "Screen"}},
                {id = "dup-node-1", meta = {["bee.machine"] = "m-dup", ["bee.machine_name"] = "Studio"}},
                {id = "dup-node-2", meta = {["bee.machine"] = "m-dup", ["bee.machine_name"] = "Studio"}},
            }
        end
        return nil
    end,
    ["bee.approvals.inbox.app.act"] = function(payload: unknown?): unknown
        local controller = ctx.get("bee.test.inbox.review")
        if type(controller) == "string" then assert(process.send(controller, "bee.test.inbox.decide", payload)) end
        return nil
    end,
    ["bee.apps.settings.app.edit_areas"] = function(): unknown
        local area = ctx.get("bee.test.settings.area")
        if type(area) ~= "string" then return nil end
        return {{id = area, title = "Test area"}}
    end,
}
