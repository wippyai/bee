-- MIT. The short-lived Agent surface shown while a launch or continuation is admitted.
-- It has no process or workspace authority; it only renders bounded status.
local appearance = require("appearance")
local frame = require("frame")
local wrap = require("wrap")
local M = {}
type Line = {y: integer, text: string, role: string?}

-- screen draws the lines, each wrapped to the window with the ones below it
-- moved down, and, where they leave a row free, the footer.
local function screen(width: integer, height: integer, preferences: appearance.Preferences, lines: {Line}, footer: string): frame.View
    local painter = frame.new(width, height, preferences)
    frame.header(painter, "AGENT")
    local below = 0
    for _, line in ipairs(lines) do
        local color = appearance.role(painter.theme, line.role or "text")
        for index, part in ipairs(wrap.lines(line.text, width - 2)) do
            if index > 1 then below = below + 1 end
            frame.line(painter, line.y + below, part, color)
        end
    end
    if height > lines[#lines].y + below then frame.footer(painter, "", footer) end
    return frame.view(painter)
end

function M.draw(width: integer, height: integer, preferences: appearance.Preferences, status: string,
    heading: string?, footer: string?): frame.View
    return screen(width, height, preferences, {{y = 3, text = heading or "Restoring Agent"}, {y = 5, text = status}}, footer or "Esc or Ctrl+Q cancels recovery")
end

-- A failed start shows why no agent runs and where the person reads what Bee
-- kept of the cause.
function M.failed(width: integer, height: integer, preferences: appearance.Preferences, status: string,
    footer: string): frame.View
    return screen(width, height, preferences, {{y = 3, text = "Agent launch failed"}, {y = 5, text = status},
        {y = 7, text = "Causes Bee kept are in BEE → Recent failures on this node.", role = "muted"}}, footer)
end

-- A refused restore names its reason and the way to a new session. While an
-- earlier agent may still run, the person can look for it and say it is gone;
-- what an ended agent left running, the person can end from here, and where
-- that fails, knowingly leave alone.
type Held = "agent" | "leftovers" | "stuck"
function M.refused(width: integer, height: integer, preferences: appearance.Preferences, reason: string, held: Held?): frame.View
    if held == "stuck" then
        return screen(width, height, preferences, {{y = 3, text = "Restoring Agent"}, {y = 5, text = "Bee could not end the processes this agent left. They may keep running"},
            {y = 6, text = "and changing the files of this session and its folders."}, {y = 7, text = "Press C to leave them running and continue this session.", role = "accent"}},
            "C leaves them running · Esc or Ctrl+Q closes")
    end
    if held == "leftovers" then
        return screen(width, height, preferences, {{y = 3, text = "Restoring Agent"}, {y = 5, text = "The agent ended, but processes it started still run in this session."},
            {y = 6, text = "They end when you stop them, or by themselves."}, {y = 7, text = "Press C to end them and continue this session.", role = "accent"}},
            "C ends them · Esc or Ctrl+Q closes")
    end
    if held then
        return screen(width, height, preferences, {{y = 3, text = "Restoring Agent"}, {y = 5, text = "Bee cannot tell whether this agent still runs."},
            {y = 6, text = "Look for it on this machine and end it if it runs."}, {y = 7, text = "Press C once it is gone to continue this session.", role = "accent"}},
            "C it is gone · Esc or Ctrl+Q closes")
    end
    return screen(width, height, preferences, {{y = 3, text = "Restoring Agent"}, {y = 5, text = "Recovery admission refused: " .. reason},
        {y = 7, text = "Close this session in Agents to start a new one.", role = "muted"}}, "Esc or Ctrl+Q closes")
end

function M.login(width: integer, height: integer, preferences: appearance.Preferences,
    notice: {code: "LOGIN_REQUIRED", provider: string, command: string}): frame.View
    local provider = notice.provider:sub(1, 1):upper() .. notice.provider:sub(2)
    return screen(width, height, preferences, {{y = 3, text = provider .. " login needed"}, {y = 5, text = "No saved login was found in this provider home."},
        {y = 7, text = "Sign in: " .. notice.command, role = "accent"}, {y = 8, text = "You can continue to the provider's sign-in screen.", role = "muted"}},
        "Enter opens " .. provider .. " · Esc closes")
end

return M
