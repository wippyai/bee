-- MIT.
local codec_protocol = require("codec_protocol")
local codec = require("codec")
return codec_protocol.of(codec, "bee.drivers.opencode.descriptor:cli")
