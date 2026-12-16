-- MIT. A supervisor admits an operation only from a dispatch function, whose
-- invocations the runtime of their node names by the function's registry ID
-- and pool generation: this node's, or another node's, which then speaks for
-- that node.
local test = require("test")
local protocol = require("protocol")

local LOCAL = "node-local"
local PEER = "node-peer"

local function admitted(from: string): (boolean, string?)
    return protocol.admitted(from, LOCAL)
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

        test.it("admits another node's dispatch function as that node, and no other process there", function()
            local ok, peer = admitted("{node-peer@bee.hive.binding:dispatch#lua.3|0x00001}")
            test.is_true(ok)
            test.eq(peer, PEER)
            for _, from in ipairs({"{node-peer@bee:workers|0x00075}", "{node-peer@bee.hive.binding:dispatch|0x00001}",
                "{node-peer@xbee.hive.binding:dispatch#lua.1|0x00001}", "{node-peer@bee.hive.binding:dispatch#lua.1x|0x00001}"}) do
                test.is_false((admitted(from)), from)
            end
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}
