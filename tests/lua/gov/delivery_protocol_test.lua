-- MIT. The delivery boundary admits only an agent's own operations and bounds
-- every field; authority stays with the facade and the owner services.
local test = require("test")
local principals = require("principals")
local bounds = require("bounds")
local delivery = require("delivery_protocol")

local function define_tests()
    test.describe("Governance delivery protocol", function()
        test.it("decodes request, status and publish identities", function()
            local request = delivery.decode_delivery({operation = "request", workspace_id = "ws", source_overlay_id = "src",
                version = "1.0.1", snapshot_digest = string.rep("a", 64)})
            test.not_nil(request)
            test.eq(request and request.operation, "request")
            test.eq(request and request.source_workspace, "src")
            local status = delivery.decode_delivery({operation = "status", workspace_id = "ws", source_overlay_id = "src",
                version = "1.0.1", source_node = "node", intent_id = "intent-1"})
            test.not_nil(status)
            test.eq(status and status.intent_id, "intent-1")
            local publish = delivery.decode_delivery({operation = "publish", workspace_id = "ws", source_overlay_id = "src",
                version = "1.0.1"})
            test.not_nil(publish)
            test.eq(publish and publish.source_workspace, "src")
        end)
        test.it("checks a frozen digest without staging through preflight", function()
            local checked = delivery.decode_delivery({operation = "preflight", workspace_id = "ws", source_overlay_id = "src",
                version = "1.0.1", snapshot_digest = string.rep("b", 64)})
            test.not_nil(checked)
            test.eq(checked and checked.operation, "preflight")
            test.eq(checked and checked.snapshot_digest, string.rep("b", 64))
            test.is_nil(delivery.decode_delivery({operation = "preflight", workspace_id = "ws", source_overlay_id = "src",
                version = "1.0.1"}))
            test.is_nil(delivery.decode_delivery({operation = "preflight", workspace_id = "ws", source_overlay_id = "src",
                version = "1.0.1", snapshot_digest = string.rep("b", 64), intent_id = "x"}))
            local schema = delivery.delivery_schema()
            test.eq(schema.type, "object")
            local operations = assert(bounds.object((assert(bounds.object(schema.properties))).operation))
            test.eq(#(principals.strings(operations.enum)), 3)
            test.is_true(#(principals.items(schema.examples)) >= 3)
        end)
        test.it("refuses unknown operations and misplaced fields", function()
            test.is_nil(delivery.decode_delivery({operation = "apply", workspace_id = "ws", source_overlay_id = "src", version = "1"}))
            test.is_nil(delivery.decode_delivery({operation = "request", workspace_id = "ws", source_overlay_id = "src",
                version = "1", snapshot_digest = string.rep("a", 64), intent_id = "x"}))
            test.is_nil(delivery.decode_delivery({operation = "request", workspace_id = "ws", source_overlay_id = "src", version = "1"}))
            test.is_nil(delivery.decode_delivery({operation = "publish", workspace_id = "ws", source_overlay_id = "src",
                version = "1", snapshot_digest = string.rep("a", 64)}))
            test.is_nil(delivery.decode_delivery({operation = "status", workspace_id = "ws", source_overlay_id = "src",
                version = "1", overlay = "bee:x"}))
            test.is_nil(delivery.decode_delivery({operation = "status", workspace_id = "ws", source_overlay_id = "src"}))
            test.is_nil(delivery.decode_delivery({operation = "request", workspace_id = "ws", source_workspace = "src",
                version = "1", snapshot_digest = string.rep("a", 64)}))
        end)
    end)
end

return test.run_cases(define_tests)
