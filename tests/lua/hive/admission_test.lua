-- MIT. The supervisor admits an operation only from this node's dispatch
-- function, whose invocations the runtime names by the function's registry ID
-- and pool generation, or from the PID registered as another node's
-- supervisor, which then speaks for that node.
local test = require("test")
local protocol = require("protocol")

local LOCAL = "node-local"
local PEER = "node-peer"
local PEER_SUPERVISOR = "{node-peer@bee:workers|0x00075}"

local function registered(node: string): string?
    if node == PEER then return PEER_SUPERVISOR end
    return nil
end

local function admitted(from: string): (boolean, string?)
    return protocol.admitted(from, LOCAL, registered)
end

local function define_tests()
    test.describe("supervisor admission", function()
        test.it("admits this node's dispatch function under any pool generation", function()
            local ok, peer = admitted("{node-local@bee.hive.binding:dispatch#lua.1|0x00001}")
            test.is_true(ok)
            test.is_nil(peer)
            test.is_true((admitted("{node-local@bee.hive.binding:dispatch#lua.42|0x00abc}")))
        end)

        test.it("refuses every other sender on this node", function()
            for _, from in ipairs({"{node-local@bee:workers|0x00010}", "{node-local@bee:terminal|0x00010}",
                "{node-local@bee.hive.binding:dispatch|0x00010}", "{node-local@bee.hive.binding:dispatcher#lua.1|0x00010}",
                "{node-local@bee.hive.binding:route#lua.1|0x00010}", "{node-local@xbee.hive.binding:dispatch#lua.1|0x00010}",
                "{node-local@bee.hive.binding:dispatch#lua.1x|0x00010}", "bee.hive.binding:dispatch#lua.1", ""}) do
                test.is_false((admitted(from)), from)
            end
        end)

        test.it("admits another node's registered supervisor as that node, and no other process there", function()
            local ok, peer = admitted(PEER_SUPERVISOR)
            test.is_true(ok)
            test.eq(peer, PEER)
            test.is_false((admitted("{node-peer@bee:workers|0x00099}")))
            test.is_false((admitted("{node-peer@bee.hive.binding:dispatch#lua.1|0x00001}")))
            test.is_false((admitted("{node-other@bee:workers|0x00075}")))
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}
