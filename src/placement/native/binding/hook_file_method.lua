-- MIT. Placement method hook_file: a bounded read of a file the CLI declares
-- readable to host hook readers under its HOME.
local hook_files = require("hook_files")
return {handle = hook_files.read}
