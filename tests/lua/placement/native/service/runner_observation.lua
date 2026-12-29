-- MIT.
local homes = require("homes")
return {snapshot = function(): {[string]: unknown}
    return {publications = homes.publications, creations = homes.creations, configuration = homes.configuration}
end}
