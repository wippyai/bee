-- SPDX-License-Identifier: MIT
-- Ends with an error it marks retryable, which the supervisor keeps on the
-- service it reports failed.
local function main()
    error(errors.new({message = "service refused sk-bee-sentinel-service-9d2e", retryable = true}))
end
return {main = main}
