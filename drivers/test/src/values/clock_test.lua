local test = require("test")
local clock = require("clock")

local function define_tests()
    test.describe("Deadlines in words", function()
        test.it("counts the days left, one or many", function()
            test.contains(clock.local_deadline(clock.deadline("36h")), "in 2 days · ")
            test.contains(clock.local_deadline(clock.deadline("24h")), "in 1 day · ")
        end)
    end)
end

return test.run_cases(define_tests)
