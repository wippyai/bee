-- MIT. Hive store schema: mutation receipts that replay repeated requests. TABLES
-- lists them in drop order.
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE bee_hive_receipts (
  receipt_key TEXT PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  reply_json TEXT
)]],
}
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "bee_hive_receipts",
}
return M
