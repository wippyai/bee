-- MIT. Callable approval owner entrypoints delegating to the domain service.
local service = require("service")
local M = {}
function M.consume(request: unknown): service.Reply return service.consume(request) end
function M.decide(request: unknown): service.Reply return service.decide(request) end
function M.decide_batch(request: unknown): service.Reply return service.decide_batch(request) end
function M.end_request(request: unknown): service.Reply return service.end_request(request) end
function M.feed_read_after(request: unknown): service.Reply return service.feed_read_after(request) end
function M.feed_snapshot(request: unknown): service.Reply return service.feed_snapshot(request) end
function M.forget_session(request: unknown): service.Reply return service.forget_session(request) end
function M.grant(request: unknown): service.Reply return service.grant(request) end
function M.inbox(request: unknown): service.Reply return service.inbox(request) end
function M.list(request: unknown): service.Reply return service.list(request) end
function M.node_summary(request: unknown): service.Reply return service.node_summary(request) end
function M.read(request: unknown): service.Reply return service.read(request) end
function M.reconcile(request: unknown): service.Reply return service.reconcile(request) end
function M.request(request: unknown): service.Reply return service.request(request) end
function M.runtime_lease(request: unknown): service.Reply return service.runtime_lease(request) end
function M.waiting(request: unknown): service.Reply return service.waiting(request) end
function M.withdraw(request: unknown): service.Reply return service.withdraw(request) end
function M.withdraw_origin(request: unknown): service.Reply return service.withdraw_origin(request) end
return M
