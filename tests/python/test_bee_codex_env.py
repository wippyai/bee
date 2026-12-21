"""Unit tests for tools/bee_codex.py environment and preflight hardening."""
from __future__ import annotations

import errno
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))

import bee_codex  # noqa: E402

THREAD_UUID = "12345678-1234-4234-8234-123456789abc"
VALID_CODEX_HELP = "Usage: codex resume\n  -s, --sandbox <MODE>\n  -a, --ask-for-approval <POLICY>\n  -C, --cd <DIR>\n"


def _completed(args: list[str], stdout: str = "", stderr: str = "", rc: int = 0) -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(args=args, returncode=rc, stdout=stdout, stderr=stderr)


class BeeCodexEnvTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="test-bee-codex-")
        self.base = Path(self._tmp.name)
        self.project = self.base / "project"
        self.central = self.base / "central"
        self.xdg = self.base / "xdg"
        self.run_dir = self.base / "run"
        self.codex_home = self.base / "codex"
        self.project.mkdir()
        sessions = self.codex_home / "sessions"
        sessions.mkdir(parents=True)
        (sessions / f"rollout-{THREAD_UUID}.jsonl").write_text("{}\n", encoding="utf-8")
        self.cfg = bee_codex.Config(
            bee="/fake/bee",
            central=str(self.central),
            project_root=str(self.project),
            xdg_config_home=str(self.xdg),
            run_dir=str(self.run_dir),
            session="bee-codex",
            tmux="/fake/tmux",
            codex="/fake/codex",
            ready_timeout=5.0,
            orig_xdg=None,
            orig_codex=str(self.codex_home),
        )

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _fake_run(self, codex_stdout: str = VALID_CODEX_HELP, codex_rc: int = 0,
                  tmux_stdout: str = "tmux 3.4\n", tmux_rc: int = 0):
        def runner(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if args == [self.cfg.bee, "--help"]:
                return _completed(args, stdout="  --workspace DIR\n")
            if args == [self.cfg.codex, "resume", "--help"]:
                return _completed(args, stdout=codex_stdout, rc=codex_rc)
            if args == [self.cfg.tmux, "-V"]:
                return _completed(args, stdout=tmux_stdout, rc=tmux_rc)
            raise AssertionError(f"Unexpected subprocess call: {args}")
        return runner

    def test_create_token_file_never_chmod_existing_run_dir(self) -> None:
        self.run_dir.mkdir(mode=0o755)
        os.chmod(self.run_dir, 0o755)
        sdir, tfile = bee_codex._create_token_file("tok-abc_123", str(self.run_dir))
        try:
            self.assertEqual(stat.S_IMODE(self.run_dir.stat().st_mode), 0o755)
            self.assertEqual(stat.S_IMODE(sdir.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(tfile.stat().st_mode), 0o600)
            self.assertEqual(bee_codex._read_token_file(tfile), "tok-abc_123")
        finally:
            bee_codex._cleanup_token_dir(sdir, tfile)

    def test_create_token_file_rejects_file_run_dir(self) -> None:
        self.run_dir.write_text("not a dir", encoding="utf-8")
        with self.assertRaises(bee_codex.BeeCodexError):
            bee_codex._create_token_file("tok-abc", str(self.run_dir))

    def test_check_hive_file_validation(self) -> None:
        hive = self.xdg / "bee" / "hive" / "hive.json"
        self.assertEqual(bee_codex._check_hive_file(self.xdg), hive)
        hive.parent.mkdir(parents=True)
        hive.write_text('{"id": "h1"}', encoding="utf-8")
        self.assertEqual(bee_codex._check_hive_file(self.xdg), hive)

        for bad in ("", "   ", "{bad", "[]", '"str"', "null"):
            with self.subTest(bad=bad):
                hive.write_text(bad, encoding="utf-8")
                with self.assertRaises(bee_codex.BeeCodexError):
                    bee_codex._check_hive_file(self.xdg)

        hive.unlink()
        hive.symlink_to(self.base / "missing-target")
        with self.assertRaises(bee_codex.BeeCodexError):
            bee_codex._check_hive_file(self.xdg)

    def test_preflight_happy_path(self) -> None:
        with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
             patch.object(bee_codex, "_check_inotify", return_value=None):
            session = bee_codex._preflight(self.cfg, THREAD_UUID)
        self.assertEqual(session.name, f"rollout-{THREAD_UUID}.jsonl")

    def test_preflight_rejects_symlink_central_bee(self) -> None:
        self.central.mkdir()
        target = self.base / "elsewhere"
        target.mkdir()
        (self.central / ".bee").symlink_to(target)
        with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
             patch.object(bee_codex, "_check_inotify", return_value=None):
            with self.assertRaisesRegex(bee_codex.BeeCodexError, "symlink"):
                bee_codex._preflight(self.cfg, THREAD_UUID)

        (self.central / ".bee").unlink()
        (self.central / ".bee").symlink_to(self.base / "dangling")
        with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
             patch.object(bee_codex, "_check_inotify", return_value=None):
            with self.assertRaisesRegex(bee_codex.BeeCodexError, "symlink"):
                bee_codex._preflight(self.cfg, THREAD_UUID)

    def test_preflight_checks_writable_nearest_parent(self) -> None:
        real_access = os.access
        for label in ("central", "xdg", "run"):
            ro_parent = self.base / f"ro-{label}"
            ro_parent.mkdir()
            sub = ro_parent / "nested" / "leaf"
            cfg = bee_codex.Config(
                **{
                    **self.cfg.__dict__,
                    ("run_dir" if label == "run" else ("xdg_config_home" if label == "xdg" else "central")): str(sub),
                }
            )
            with self.subTest(target=label):
                def fake_access(path: object, mode: int, _ro: Path = ro_parent) -> bool:
                    if Path(os.fspath(path)) == _ro and (mode & os.W_OK):
                        return False
                    return real_access(path, mode)

                with patch.object(bee_codex.os, "access", side_effect=fake_access), \
                     patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
                     patch.object(bee_codex, "_check_inotify", return_value=None):
                    with self.assertRaisesRegex(bee_codex.BeeCodexError, "not writable"):
                        bee_codex._preflight(cfg, THREAD_UUID)

    def test_preflight_codex_resume_help_flags(self) -> None:
        bad_outputs = [
            ("missing sandbox", "  --ask-for-approval P\n  --cd D\n", 0),
            ("missing approval", "  --sandbox S\n  --cd D\n", 0),
            ("missing cd", "  --sandbox S\n  --ask-for-approval P\n", 0),
            ("prefix only", "  --sandbox-mode S\n  --ask-for-approval P\n  --cd D\n", 0),
            ("nonzero exit", VALID_CODEX_HELP, 1),
        ]
        for case, out, rc in bad_outputs:
            with self.subTest(case=case):
                with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run(codex_stdout=out, codex_rc=rc)), \
                     patch.object(bee_codex, "_check_inotify", return_value=None):
                    with self.assertRaisesRegex(bee_codex.BeeCodexError, "resume --help"):
                        bee_codex._preflight(self.cfg, THREAD_UUID)

    def test_preflight_tmux_version(self) -> None:
        for ok in ("tmux 3.2\n", "tmux 3.2a\n", "tmux 3.4\n", "tmux 3.10\n", "tmux 4.0\n"):
            with self.subTest(ok=ok):
                with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run(tmux_stdout=ok)), \
                     patch.object(bee_codex, "_check_inotify", return_value=None):
                    bee_codex._preflight(self.cfg, THREAD_UUID)

        for bad, rc in (("tmux 3.1c\n", 0), ("tmux 2.9a\n", 0), ("tmux unknown\n", 0), ("tmux 3.4\n", 1)):
            with self.subTest(bad=bad, rc=rc):
                with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run(tmux_stdout=bad, tmux_rc=rc)), \
                     patch.object(bee_codex, "_check_inotify", return_value=None):
                    with self.assertRaisesRegex(bee_codex.BeeCodexError, "tmux"):
                        bee_codex._preflight(self.cfg, THREAD_UUID)

    def test_preflight_inotify_retry_and_exhaustion(self) -> None:
        transient = bee_codex.BeeCodexError(
            f"inotify check failed (0/4 instances: {os.strerror(errno.EMFILE)}). "
            "Increase fs.inotify.max_user_instances or close unused watchers."
        )
        sleeps: list[float] = []
        clock = [100.0]

        def fake_monotonic() -> float:
            return clock[0]

        def fake_sleep(dt: float) -> None:
            sleeps.append(dt)
            clock[0] += dt

        with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
             patch.object(bee_codex, "_check_inotify", side_effect=[transient, transient, None]), \
             patch.object(bee_codex.time, "monotonic", side_effect=fake_monotonic), \
             patch.object(bee_codex.time, "sleep", side_effect=fake_sleep):
            bee_codex._preflight(self.cfg, THREAD_UUID)
        self.assertEqual(len(sleeps), 2)

        sleeps.clear()
        clock[0] = 200.0
        with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
             patch.object(bee_codex, "_check_inotify", side_effect=transient), \
             patch.object(bee_codex.time, "monotonic", side_effect=fake_monotonic), \
             patch.object(bee_codex.time, "sleep", side_effect=fake_sleep):
            with self.assertRaisesRegex(bee_codex.BeeCodexError, "retried for 5s.*fs.inotify.max_user_instances"):
                bee_codex._preflight(self.cfg, THREAD_UUID)
        self.assertGreaterEqual(sum(sleeps), 5.0)

        sleeps.clear()
        non_transient = bee_codex.BeeCodexError(
            f"inotify check failed (0/4 instances: {os.strerror(errno.EACCES)})."
        )
        with patch.object(bee_codex.subprocess, "run", side_effect=self._fake_run()), \
             patch.object(bee_codex, "_check_inotify", side_effect=non_transient), \
             patch.object(bee_codex.time, "sleep", side_effect=fake_sleep):
            with self.assertRaises(bee_codex.BeeCodexError):
                bee_codex._preflight(self.cfg, THREAD_UUID)
        self.assertEqual(sleeps, [])


if __name__ == "__main__":
    unittest.main()
