-- MIT. The production IO of the carrier's steps: function calls and messages
-- in the authority of the process that runs them.
local funcs = require("funcs")
local process = require("process")
local time = require("time")
local uuid = require("uuid")
local carrier_types = require("carrier_types")
local M = {}
-- The name the carrier of an attempt is registered under.
M.CARRIER = "bee.harness.carrier/"
function M.now_ms(): integer return math.floor(time.now():unix_nano() / 1000000) end
function M.io(after: ((string) -> ())?): carrier_types.IO
    return {
        call = function(target: string, request: unknown): (unknown, string?)
            local result, err = funcs.call(target, request)
            if err then return nil, tostring(err) end
            return result, nil
        end,
        send = function(target: string, topic: string, payload: unknown) process.send(target, topic, payload) end,
        self_pid = function(): string return tostring(process.pid()) end,
        now_ms = M.now_ms,
        pause = function(ms: integer) time.sleep(tostring(ms) .. "ms") end,
        key = function(): string
            local key, key_error = uuid.v7()
            if not key then error("allocate request key: " .. tostring(key_error)) end
            return key
        end,
        after = after,
    }
end
return M
