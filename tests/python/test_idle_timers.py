"""An idle node runs no periodic timer: tickers and tick intervals are named here."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]

# Files that create a repeating ticker. Each stops when nothing it shows changes.
TICKERS = {
    "src/apps/processes/app/app.lua": "samples every second while the view is not paused",
    "src/harness/app/picker.lua": "refreshes the agent list while the picker is open",
}
# Files that run a repeating sweep while attempts are live.
SWEEPS = {
    "src/placement/docker/binding/methods.lua": "Docker container supervision has no runtime event",
    "src/placement/docker/service/image_owner.lua": "Docker container supervision has no runtime event",
}
PERIODIC = re.compile(r"time\.ticker\(|:ticker\(|\bevery\s*=|\btick_ms\b|\bpoll_ms\b")


class IdleTimers(unittest.TestCase):
    def sources(self):
        for path in sorted((ROOT / "src").rglob("*.lua")):
            yield path.relative_to(ROOT).as_posix(), path.read_text()

    def test_only_named_files_create_a_repeating_ticker(self):
        found = {name for name, text in self.sources() if PERIODIC.search(text)}
        self.assertEqual(found, set(TICKERS))

    def test_only_named_files_reschedule_a_sweep_on_a_fixed_interval(self):
        found = {name for name, text in self.sources() if "SWEEP_INTERVAL_MS" in text or "task.defer(" in text}
        found.discard("src/process/task.lua")
        self.assertEqual(found, set(SWEEPS))
