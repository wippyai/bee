-- MIT. The person's word that an agent whose end nobody can prove has ended.
local service = require("service")
local function handle(request: unknown): service.Reply
    return service.clear(request)
end
return {handle = handle}
