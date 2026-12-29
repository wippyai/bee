"""The CI fingerprint covers every repository file the test composition reads."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from build import ci
from tests.runner import compose

ROOT = Path(__file__).resolve().parents[2]


class CompositionTests(unittest.TestCase):
    def test_the_application_key_covers_what_compose_reads(self):
        read = set()

        def recording(function):
            def call(source, *args, **kwargs):
                read.add(Path(source))
                return function(source, *args, **kwargs)
            return call

        with tempfile.TemporaryDirectory() as directory:
            tests = Path(directory)
            (tests / "lua/hub").mkdir(parents=True)
            with patch.object(compose, "TESTS", tests), patch.object(compose, "STATE", tests / ".wippy"), \
                 patch.object(compose, "COMPOSITION", tests / ".wippy/composition"), \
                 patch.object(compose, "DRIVERS_COMPOSITION", tests / ".wippy/composition-drivers"), \
                 patch.object(shutil, "copytree", recording(shutil.copytree)), \
                 patch.object(shutil, "copy", recording(shutil.copy)), \
                 patch.object(Path, "read_text", recording(Path.read_text)), \
                 patch.object(Path, "read_bytes", recording(Path.read_bytes)):
                compose.compose()

        sources = sorted(str(path.relative_to(ROOT)) for path in read
                         if path.is_relative_to(ROOT) and not path.is_relative_to(tests))
        composed = set(subprocess.check_output(["git", "ls-files", "--", *sources], cwd=ROOT, text=True).splitlines())
        self.assertTrue(any(name.startswith("drivers/src/") for name in composed))
        with patch.object(ci, "fingerprint", side_effect=lambda paths, extra: paths):
            covered = {str(path.relative_to(ROOT)) for path in ci.application_key()}
        self.assertEqual(sorted(composed - covered), [])


if __name__ == "__main__":
    unittest.main()
