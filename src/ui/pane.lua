-- MIT. What a pane shows of a producer's frame.
local M = {}

type Frame = {frame_width: integer?, frame_height: integer?}

-- A pane of width by height shows a frame drawn for that size, and a frame
-- whose producer states no size.
function M.fits(frame: Frame, width: integer, height: integer): boolean
    if not frame.frame_width then return true end
    return frame.frame_width == width and frame.frame_height == height
end

return M
