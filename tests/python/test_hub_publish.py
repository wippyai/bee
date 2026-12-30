from build import ci
from pathlib import Path
import tempfile
import unittest
import yaml
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]



class HubPublishTest(unittest.TestCase):
    def test_workflow_packages_exact_bytes_and_refuses_platform_pack_drift(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
        package = next(step["run"] for step in workflow["jobs"]["build"]["steps"] if step.get("name") == "Package with checksum")
        verify = next(step["run"] for step in workflow["jobs"]["release"]["steps"] if step.get("name") == "Verify every binary embeds the release pack")
        scratch = ROOT / ".wippy/workflow-tests"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as directory:
            folder = Path(directory)
            (folder / "dist").mkdir()
            (folder / "dist/bee").write_bytes(b"fixture binary")
            (folder / "dist/bee.wapp").write_bytes(b"fixture embedded pack")
            builder = folder / ".wippy/bin/wippy-builder"
            builder.parent.mkdir(parents=True)
            builder.write_text('#!/bin/sh\ncp "$2" "$4"\n')
            builder.chmod(0o755)
            self.assertIn('make release-package', package)
            for target in ["linux/amd64", "linux/arm64", "darwin/amd64", "darwin/arm64"]:
                with patch.object(ci, 'ROOT', folder):
                    ci.package(target, "0.2.0-alpha.1")
            self.assertEqual((folder / "dist/bee-0.2.0-alpha.1.wapp").read_bytes(), b"fixture embedded pack")
            self.assertEqual(verify, 'make release-verify')
            with patch.object(ci, 'ROOT', folder):
                ci.verify_release()
            (folder / "dist/bee-darwin-arm64.wapp.sha256").write_text("0" * 64 + "  bee-0.2.0-alpha.1.wapp\n")
            with patch.object(ci, 'ROOT', folder):
                with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                    ci.verify_release()

    def test_release_uploads_and_publishes_the_embedded_pack(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
        steps = workflow["jobs"]["build"]["steps"]
        uploads = [step["with"]["path"] for step in steps if "actions/upload-artifact@" in step.get("uses", "")]
        self.assertTrue(any(".wapp" in paths for paths in uploads))
        release = workflow["jobs"]["release"]["steps"]
        create = next(step["run"] for step in release if step.get("name") == "Create the release")
        self.assertIn('make release-publish', create)
        self.assertTrue(any(step.get('run') == 'make release-verify' for step in release))
        self.assertIn("hub-publish:", (ROOT / "Makefile").read_text())


if __name__ == "__main__":
    unittest.main()
