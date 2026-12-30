-- MIT.
local test = require("test")
local pane = require("pane")

local function define_tests()
    test.describe("pane", function()
        test.it("shows a frame drawn for its size", function()
            test.is_true(pane.fits({frame_width = 80, frame_height = 24}, 80, 24))
        end)

        test.it("holds back a frame drawn for another width or height", function()
            test.is_false(pane.fits({frame_width = 80, frame_height = 24}, 110, 24))
            test.is_false(pane.fits({frame_width = 80, frame_height = 24}, 80, 28))
        end)

        test.it("shows a frame of unstated size", function()
            test.is_true(pane.fits({}, 110, 28))
        end)
    end)
end

return test.run_cases(define_tests)
