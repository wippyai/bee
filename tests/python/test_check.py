"""The combined gate runs every stage serially and preserves a failed stage's exit status."""
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CheckTests(unittest.TestCase):
    def check(self, stages):
        return subprocess.run(["make", "--no-print-directory", "check", "MAKE=" + stages, "TESTS=ignored"],
                              cwd=ROOT, capture_output=True, text=True)

    def test_all_stages_run_serially_with_the_full_suite(self):
        result = self.check("echo")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[-1],
                         "--no-print-directory -j1 lint fixture-lint boot-check test TESTS=")

    def test_a_failed_stage_fails_the_gate(self):
        self.assertNotEqual(self.check("false").returncode, 0)


if __name__ == "__main__":
    unittest.main()
