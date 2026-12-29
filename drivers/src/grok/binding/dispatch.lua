-- MIT. Shared dispatch plus the Grok ACP launch.
local universal = require("universal")
local acp = require("acp")
return {handle = function(raw: unknown): unknown return acp.launch(raw, universal.dispatch) end}
