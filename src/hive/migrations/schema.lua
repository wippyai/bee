-- MIT. Schema of the Hive store: the receipts of mutations, which replay a
-- repeated request.
-- TABLES lists them in drop order.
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
