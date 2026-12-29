-- MIT. A codec as a function found by meta.codec.
local codec = require("codec")
local normalizer = require("normalizer")
return {handle = normalizer.serve(codec)}
