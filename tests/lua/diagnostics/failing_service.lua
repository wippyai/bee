-- SPDX-License-Identifier: MIT
local function main()
    error(errors.new({message = "service refused sk-bee-sentinel-service-9d2e", retryable = true}))
end
return {main = main}
