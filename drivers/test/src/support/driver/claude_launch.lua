-- MIT.
local universal = require("universal")
local placements = require("placements")
return universal.launch("bee.drivers.claude.descriptor:cli", placements.NATIVE)
