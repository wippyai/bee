-- MIT. Which of a producer's frames a pane accepts. A pane shows the last frame
-- it accepted.
local M = {}

type Frame = {frame_width: integer?, frame_height: integer?}

-- A pane of width by height accepts a frame drawn for that size, and a frame
-- whose producer states no size.
function M.fits(frame: Frame, width: integer, height: integer): boolean
    if not frame.frame_width then return true end
    return frame.frame_width == width and frame.frame_height == height
end

return M
