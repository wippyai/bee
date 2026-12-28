-- SPDX-License-Identifier: MIT
-- How a producer hands the raw text of a failure to the person's ring.
local funcs = require("funcs")
local logger = require("logger")
local registry = require("registry")
local bounds = require("bounds")
local utf8_text = require("utf8_text")
local M = {}
-- announced says the producer raises the notice of this failure itself.
type Failure = {kind: string, id: string, stage: string, label: string, reason: string, cause: unknown, announced: boolean?}

-- keep records one failure and reports whether the ring holds it. The answer
-- carries no text of the cause.
function M.keep(failure: Failure): boolean
    local label = utf8_text.cut((failure.label:gsub("%c", " ")), 160)
    local reply, call_error = funcs.call("bee.diagnostics:record", {kind = failure.kind, id = failure.id, stage = failure.stage,
        label = label, reason = failure.reason, cause = tostring(failure.cause), announced = failure.announced})
    local kept = bounds.object(reply)
    return not call_error and kept ~= nil and kept.ok == true
end
-- service keeps the text of an error Bee did not write under the service it
-- concerns, named by its declared title, and answers the reason Bee wrote,
-- which is all that leaves the node.
function M.service(id: string, stage: string, reason: string, cause: unknown): string
    local entry = registry.get(id)
    local meta = entry and bounds.object(entry.meta)
    local title = meta and type(meta.title) == "string" and meta.title or id
    if not M.keep({kind = "service", id = id, stage = stage, label = title, reason = reason, cause = cause}) then
        logger:error("A service's error text was not kept", {service = id, stage = stage})
    end
    return reason
end
return M
