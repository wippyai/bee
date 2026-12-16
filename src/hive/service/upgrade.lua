-- MIT. The state a Hive supervisor hands its upgraded code. ADMISSION marks
-- state saved by a supervisor that admitted every operation it queued; code
-- before it admitted none, so restoring state without it keeps no queued
-- operation and names each caller to refuse.
local protocol = require("protocol")
local demand_owner = require("demand_owner")

local M = {}
M.ADMISSION = 1
M.RETRY = "this node upgraded while the operation waited; retry it"

type Saved = {admission: integer?, parked: {[string]: {protocol.Forwarded}}, applications: {protocol.Forwarded},
    services: {[string]: string}, names: {[string]: string}, demanded: demand_owner.Owners}
type Refused = {caller: string, reply_topic: string}
type Restored = {parked: {[string]: {protocol.Forwarded}}, applications: {protocol.Forwarded}, demanded: demand_owner.Owners?,
    refused: {Refused}}
M.Saved = Saved

local function refuse(refused: {Refused}, request: unknown)
    if type(request) == "table" and type(request.caller) == "string" and type(request.reply_topic) == "string" then
        refused[#refused + 1] = {caller = request.caller, reply_topic = request.reply_topic}
    end
end

function M.restore(saved: Saved?): Restored
    if not saved then return {parked = {}, applications = {}, demanded = nil, refused = {}} end
    if saved.admission == M.ADMISSION then
        return {parked = saved.parked, applications = saved.applications, demanded = saved.demanded, refused = {}}
    end
    local refused: {Refused} = {}
    for _, waiting in pairs(saved.parked or {}) do
        for _, request in ipairs(waiting) do refuse(refused, request) end
    end
    for _, request in ipairs(saved.applications or {}) do refuse(refused, request) end
    for _, owner in pairs(saved.demanded or {}) do
        local kept = {}
        for _, dispatch in ipairs(owner.queue) do
            local data: unknown = dispatch.data
            if type(data) == "table" and data.hive ~= nil then refuse(refused, data.hive)
            else kept[#kept + 1] = dispatch end
        end
        owner.queue = kept
    end
    return {parked = {}, applications = {}, demanded = saved.demanded, refused = refused}
end

return M
