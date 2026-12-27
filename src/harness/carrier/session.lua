-- MIT. What a carrier holds while it runs one attempt: the attempt's spec, the
-- checkpoint it commits, and what it observed since.
local checkpoint = require("checkpoint")
local driver_types = require("driver_types")
local placement_types = require("placement_types")
local settle = require("settle")
local stream_json = require("stream_json")
local M = {}

type OutputState = "open" | "complete" | "truncated" | "unobserved" | "incomplete"
type Session = {
    spec: placement_types.Spec,
    turn_id: string,
    turn_open: boolean,
    epoch: integer,
    revision: integer,
    -- A commit whose answer was lost; its records may already stand.
    unanswered: {[string]: unknown}?,
    checkpoint: checkpoint.Checkpoint,
    decoder: stream_json.Decoder,
    normalizer: {[string]: unknown}?,
    terminal: driver_types.Terminal?,
    stream_ended: boolean,
    exit: settle.Exit?,
    eof: {stdout: boolean, stderr: boolean},
    runner: string?,
    runner_ended: boolean?,
    attempt_started: boolean?,
    placement_state: placement_types.ExecutionState?,
    start_failure: string?,
    start_cancelled: boolean?,
    settled: settle.Settlement?,
    recovered: boolean,
    output: OutputState,
    pending_hint: {page_id: string, scanned_through: integer}?,
    -- What the person reads of the last hook its agent reported.
    activity: string?,
    stderr_sequence: integer,
    last_sequence: {stdout: integer, stderr: integer},
    held_from: integer?,
    dropping_stdout: boolean,
}
return M
