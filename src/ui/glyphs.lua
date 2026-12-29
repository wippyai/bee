-- MIT. Single-cell monochrome glyphs beside names and state words, in text color.
local M = {}

M.app = "▣"
M.driver = "⌁"
M.package = "◫"
M.hive = "⬡"
M.capability = "◆"

M.installed = "✓"
M.update = "↑"
M.waiting = "◷"
M.installing = "⇣"
M.removed = "✗"
M.replaced = "↻"
M.warning = "⚠"

-- For the single-cell check.
M.all = {M.app, M.driver, M.package, M.hive, M.capability, M.installed, M.update, M.waiting,
    M.installing, M.removed, M.replaced, M.warning}

return M
