-- MIT. Shared driver methods for bindings whose descriptor says everything.
local universal = require("universal")
return {
    prepare = universal.prepare,
    dispatch = universal.dispatch,
    normalize = universal.normalize,
    configure = universal.plain_configure,
    locate = universal.locate,
}
