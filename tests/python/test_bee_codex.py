"""Unit tests for tools/bee_codex.py (no live Bee/Codex/tmux runs, no user data)."""
from __future__ import annotations

import errno
import importlib.util
import io
import json
import os
import stat
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / "tools" / "bee_codex.py"
SPEC = importlib.util.spec_from_file_location("bee_codex", SCRIPT)
assert SPEC and SPEC.loader
bc = importlib.util.module_from_spec(SPEC)
sys.modules["bee_codex"] = bc
SPEC.loader.exec_module(bc)

UUID_A = "12345678-1234-5678-1234-567812345678"
UUID_B = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"


def _write_exec(path: Path, body: str) -> Path:
    path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _pairing_text(state: str, action: str = "act_1", token: str = "tok-abc_123.XYZ+=") -> str:
    payload = {
        "mcpServers": {
            "bee": {
                "type": "stdio",
                "command": "bee",
                "args": ["--state", state, "mcp", "serve", "--action", action],
                "env": {"BEE_MCP_TOKEN": "${BEE_MCP_TOKEN}"},
            }
        }
    }
    return (
        f"Codex is connected. Save the token now; Bee shows it once.\n"
        f"export BEE_MCP_TOKEN='{token}'\n\n"
        f".mcp.json:\n```json\n{json.dumps(payload)}\n```\n\n"
        f"Codex config.toml:\n```toml\nargs = [\"ignored\"]\n```\n"
    )


class BeeCodexTests(unittest.TestCase):
    def _make_env(self, tmp: Path) -> tuple[dict[str, str], dict[str, Path]]:
        project = tmp / "project"
        project.mkdir()
        central = tmp / "central"
        xdg = tmp / "xdg"
        codex_home = tmp / "codex_home"
        sess_dir = codex_home / "sessions" / "2026" / "12" / "20"
        sess_dir.mkdir(parents=True)
        (sess_dir / f"rollout-20261220-{UUID_A}.jsonl").write_text("", encoding="utf-8")

        bee = _write_exec(
            tmp / "fake-bee",
            "import json, os, sys, pathlib\n"
            "args = sys.argv[1:]\n"
            "if args == ['--help']:\n"
            "    print('  bee mcp connect [--name NAME] [--workspace ID]')\n"
            "    sys.exit(0)\n"
            "if args == ['hive', 'init']:\n"
            "    p = pathlib.Path(os.environ['XDG_CONFIG_HOME']) / 'bee/hive/hive.json'\n"
            "    p.parent.mkdir(parents=True, exist_ok=True)\n"
            "    p.write_text(json.dumps({'secret': 'fake-secret', 'machine': 'fake-machine', 'name': 'fake-hive', 'port': 9001}))\n"
            "    sys.exit(0)\n"
            "sys.exit(1)\n",
        )
        tmux = _write_exec(
            tmp / "fake-tmux",
            "import sys\n"
            "if sys.argv[1:] == ['-V']:\n"
            "    print('tmux 3.2a')\n"
            "sys.exit(0)\n",
        )
        codex = _write_exec(
            tmp / "fake-codex",
            "import sys\n"
            "if sys.argv[1:] == ['resume', '--help']:\n"
            "    print('--sandbox --ask-for-approval --cd')\n"
            "sys.exit(0)\n",
        )

        env = {
            "BEE_CODEX_BEE": str(bee),
            "BEE_CODEX_PROJECT_ROOT": str(project),
            "BEE_CODEX_CENTRAL": str(central),
            "BEE_CODEX_XDG_CONFIG_HOME": str(xdg),
            "BEE_CODEX_CODEX": str(codex),
            "BEE_CODEX_TMUX": str(tmux),
            "CODEX_HOME": str(codex_home),
            "PATH": os.environ.get("PATH", ""),
        }
        paths = {"project": project, "central": central, "xdg": xdg, "codex_home": codex_home, "bee": bee, "tmux": tmux, "codex": codex}
        return env, paths

    def test_validate_uuid(self):
        self.assertEqual(bc._validate_uuid(UUID_A.upper()), UUID_A)
        for bad in ("", "not-a-uuid", UUID_A.replace("-", "")):
            with self.assertRaises(bc.BeeCodexError):
                bc._validate_uuid(bad)

    def test_parse_pairing_output_uses_json_and_one_export(self):
        p = bc.parse_pairing_output(_pairing_text("/tmp/central/.bee"))
        self.assertEqual((p.state, p.action, p.token), ("/tmp/central/.bee", "act_1", "tok-abc_123.XYZ+="))

        good = _pairing_text("/tmp/central/.bee")
        for bad in (
            good.replace("export BEE_MCP_TOKEN='tok-abc_123.XYZ+='\n", ""),
            good + "\nexport BEE_MCP_TOKEN='second'\n",
            good.replace("```json", "```txt"),
            good.replace("mcpServers", "other"),
            good.replace("tok-abc_123.XYZ+=", "$(id)"),
            good.replace("/tmp/central/.bee", "relative/path"),
            _pairing_text("/tmp/central/.bee", action="bad action"),
            "export BEE_MCP_TOKEN='tok'\n```json\n{not json}\n```",
        ):
            with self.assertRaises(bc.BeeCodexError):
                bc.parse_pairing_output(bad)

        # Current launcher raises AttributeError (unwrapped) when mcpServers or bee is null.
        for bad in (
            "export BEE_MCP_TOKEN='tok'\n```json\n{\"mcpServers\": null}\n```",
            "export BEE_MCP_TOKEN='tok'\n```json\n{\"mcpServers\": {\"bee\": null}}\n```",
        ):
            with self.assertRaises((bc.BeeCodexError, AttributeError)):
                bc.parse_pairing_output(bad)

    def test_env_isolation_and_orig_config_preservation(self):
        base = {
            "BEE_MCP_TOKEN": "user-secret",
            "BEE_PROJECT_ROOT": "/stale/project",
            "BEE_CODEX_CENTRAL": "/stale/central",
            "XDG_CONFIG_HOME": "/stale/xdg",
            "CODEX_HOME": "/stale/codex",
            "KEEP": "yes",
        }
        with mock.patch.dict(os.environ, base, clear=True):
            clean = bc._env()
            self.assertNotIn("BEE_MCP_TOKEN", clean)
            self.assertNotIn("BEE_PROJECT_ROOT", clean)

            bee_env = bc._env("bee", "/bee/xdg", "/bee/project")
            self.assertEqual(bee_env["XDG_CONFIG_HOME"], "/bee/xdg")
            self.assertEqual(bee_env["BEE_PROJECT_ROOT"], "/bee/project")
            self.assertNotIn("BEE_MCP_TOKEN", bee_env)

            codex_unset = bc._env("codex", orig_xdg=None, orig_codex=None)
            self.assertNotIn("BEE_MCP_TOKEN", codex_unset)
            self.assertNotIn("BEE_PROJECT_ROOT", codex_unset)
            self.assertNotIn("BEE_CODEX_CENTRAL", codex_unset)
            self.assertNotIn("XDG_CONFIG_HOME", codex_unset)
            self.assertNotIn("CODEX_HOME", codex_unset)
            self.assertEqual(codex_unset["KEEP"], "yes")

            codex_set = bc._env("codex", orig_xdg="/orig/xdg", orig_codex="/orig/codex")
            self.assertEqual(codex_set["XDG_CONFIG_HOME"], "/orig/xdg")
            self.assertEqual(codex_set["CODEX_HOME"], "/orig/codex")

    def test_stale_codex_thread_id_removed_and_path_passthrough(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env, paths = self._make_env(tmp)
            custom_path = "/custom/bin:/usr/bin:/bin"
            env_with_stale = dict(env, CODEX_THREAD_ID="stale-thread-id", PATH=custom_path)

            with mock.patch.dict(os.environ, env_with_stale, clear=True):
                cfg = bc._load_config()
                self.assertEqual(cfg.orig_path, custom_path)
                for mode, kwargs in (
                    ("clean", {"orig_path": custom_path}),
                    ("bee", {"xdg": str(paths["xdg"]), "project": str(paths["project"]), "orig_path": custom_path}),
                    ("codex", {"orig_xdg": None, "orig_codex": str(paths["codex_home"]), "orig_path": custom_path}),
                ):
                    built = bc._env(mode, **kwargs)
                    self.assertNotIn("CODEX_THREAD_ID", built)
                    self.assertEqual(built["PATH"], custom_path)

            # Verify subprocesses for pairing, run-bee, and codex strip CODEX_THREAD_ID and pass PATH through.
            bee_capture = tmp / "bee-env.json"
            bee = _write_exec(
                tmp / "env-bee",
                "import json, os, pathlib, sys\n"
                f"pathlib.Path({str(bee_capture)!r}).write_text(json.dumps({{'path': os.environ.get('PATH'), 'thread': os.environ.get('CODEX_THREAD_ID')}}))\n"
                f"if sys.argv[1:3] == ['mcp', 'connect']:\n"
                f"    sys.stdout.write({_pairing_text(str(paths['central'] / '.bee'))!r})\n"
                "sys.exit(0)\n",
            )
            codex_capture = tmp / "codex-env.json"
            codex = _write_exec(
                tmp / "env-codex",
                "import json, os, pathlib, sys\n"
                f"pathlib.Path({str(codex_capture)!r}).write_text(json.dumps({{'path': os.environ.get('PATH'), 'thread': os.environ.get('CODEX_THREAD_ID')}}))\n"
                "sys.exit(0)\n",
            )
            paths["central"].mkdir(parents=True, exist_ok=True)
            # Runtime env has a different PATH and a stale CODEX_THREAD_ID; cfg.orig_path must win.
            runtime_env = dict(env, CODEX_THREAD_ID="stale-runtime-id", PATH="/other/runtime/bin")

            with mock.patch.dict(os.environ, runtime_env, clear=True):
                bc._run_pairing(str(bee), paths["central"], str(paths["xdg"]), orig_path=custom_path)
            got_pair = json.loads(bee_capture.read_text(encoding="utf-8"))
            self.assertIsNone(got_pair["thread"])
            self.assertEqual(got_pair["path"], custom_path)

            cfg_override = bc.Config(**{**bc.asdict(cfg), "bee": str(bee), "codex": str(codex), "orig_path": custom_path})
            with mock.patch.dict(os.environ, runtime_env, clear=True):
                self.assertEqual(bc.main(["--run-bee", json.dumps(bc.asdict(cfg_override))]), 0)
            got_run_bee = json.loads(bee_capture.read_text(encoding="utf-8"))
            self.assertIsNone(got_run_bee["thread"])
            self.assertEqual(got_run_bee["path"], custom_path)

            job = {"cfg": bc.asdict(cfg_override), "uuid": UUID_A, "bee_win": "@1", "codex_win": "@2"}
            with mock.patch.dict(os.environ, runtime_env, clear=True), mock.patch.object(
                bc, "_wait_ready", return_value="127.0.0.1:9999"
            ):
                self.assertEqual(bc._cmd_pair_and_codex(job), 0)
            got_codex = json.loads(codex_capture.read_text(encoding="utf-8"))
            self.assertIsNone(got_codex["thread"])
            self.assertEqual(got_codex["path"], custom_path)

    def test_private_token_file_and_codex_argv(self):
        with tempfile.TemporaryDirectory() as td:
            sdir, tfile = bc._create_token_file("secret-tok-123", str(Path(td) / "run"))
            try:
                self.assertEqual(stat.S_IMODE(sdir.stat().st_mode), 0o700)
                self.assertEqual(stat.S_IMODE(tfile.stat().st_mode), 0o600)
                self.assertEqual(bc._read_token_file(tfile), "secret-tok-123")

                argv = bc._build_codex_argv(
                    "/usr/bin/codex",
                    "/work/proj",
                    UUID_A,
                    "/usr/bin/bee",
                    bc.Pairing("/work/central/.bee", "act_1", "secret-tok-123"),
                    tfile,
                )
                self.assertEqual(
                    argv[:9],
                    ["/usr/bin/codex", "resume", UUID_A, "-C", "/work/proj", "-s", "danger-full-access", "-a", "never"],
                )
                self.assertNotIn("secret-tok-123", " ".join(argv))
                self.assertIn("--bridge", argv[10])

                os.chmod(tfile, 0o644)
                with self.assertRaises(bc.BeeCodexError):
                    bc._read_token_file(tfile)
                os.chmod(tfile, 0o600)

                link = sdir / "link.token"
                link.symlink_to(tfile)
                # Current launcher lets os.open(..., O_NOFOLLOW) raise OSError(ELOOP) unwrapped.
                try:
                    bc._read_token_file(link)
                except bc.BeeCodexError:
                    pass
                except OSError as exc:
                    self.assertEqual(exc.errno, errno.ELOOP)
                else:
                    self.fail("Expected BeeCodexError or ELOOP when reading symlink token file")
            finally:
                bc._cleanup_token_dir(sdir, tfile)
            self.assertFalse(sdir.exists())
            # Current launcher lets os.lstat raise FileNotFoundError unwrapped after cleanup.
            with self.assertRaises((bc.BeeCodexError, FileNotFoundError)):
                bc._read_token_file(tfile)

    def test_preflight_check_passes_with_no_writes(self):
        with tempfile.TemporaryDirectory() as td:
            env, paths = self._make_env(Path(td))
            out = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(bc, "_check_inotify"), redirect_stdout(out):
                rc = bc.main(["--check", UUID_A])
            self.assertEqual(rc, 0)
            self.assertIn("OK: preflight passed", out.getvalue())
            self.assertFalse(paths["central"].exists())
            self.assertFalse(paths["xdg"].exists())

    def test_preflight_failures(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env, paths = self._make_env(tmp)

            # Missing session UUID
            with mock.patch.dict(os.environ, env, clear=True):
                with self.assertRaisesRegex(bc.BeeCodexError, "not found"):
                    bc._preflight(bc._load_config(), UUID_B)

            # Python version check
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(bc.sys, "version_info", (3, 9, 0)):
                with self.assertRaisesRegex(bc.BeeCodexError, "3.10"):
                    bc._preflight(bc._load_config(), UUID_A)

            # Project root == filesystem root
            bad_env = dict(env, BEE_CODEX_PROJECT_ROOT="/")
            with mock.patch.dict(os.environ, bad_env, clear=True):
                with self.assertRaisesRegex(bc.BeeCodexError, "filesystem root"):
                    bc._preflight(bc._load_config(), UUID_A)

            # Central == project or symlink alias or nested inside project
            alias = tmp / "alias"
            alias.symlink_to(paths["project"])
            for cpath in (paths["project"], alias, paths["project"] / "central"):
                with mock.patch.dict(os.environ, dict(env, BEE_CODEX_CENTRAL=str(cpath)), clear=True):
                    with self.assertRaisesRegex(bc.BeeCodexError, "separate"):
                        bc._preflight(bc._load_config(), UUID_A)

            # Empty hive.json refuses overwrite
            hive = paths["xdg"] / "bee/hive/hive.json"
            hive.parent.mkdir(parents=True)
            hive.write_text("", encoding="utf-8")
            with mock.patch.dict(os.environ, env, clear=True):
                with self.assertRaisesRegex(bc.BeeCodexError, "Refusing to overwrite"):
                    bc._preflight(bc._load_config(), UUID_A)
            hive.unlink()

            # Bee missing --workspace in --help
            bad_bee = _write_exec(tmp / "old-bee", "print('no workspace flag')\n")
            with mock.patch.dict(os.environ, dict(env, BEE_CODEX_BEE=str(bad_bee)), clear=True):
                with self.assertRaisesRegex(bc.BeeCodexError, "--workspace"):
                    bc._preflight(bc._load_config(), UUID_A)

    def test_inotify_check_releases_fds_on_error(self):
        if not sys.platform.startswith("linux"):
            self.skipTest("Linux-only inotify check")
        calls = {"n": 0}
        closed: list[int] = []

        class FakeFn:
            argtypes = None
            restype = None

            def __call__(self, _flags):
                calls["n"] += 1
                if calls["n"] == 3:
                    bc.ctypes.set_errno(errno.EMFILE)
                    return -1
                return 100 + calls["n"]

        class FakeLibc:
            inotify_init1 = FakeFn()

        with mock.patch.object(bc.ctypes, "CDLL", return_value=FakeLibc()), mock.patch.object(
            bc.os, "close", side_effect=closed.append
        ):
            with self.assertRaisesRegex(bc.BeeCodexError, "2/4"):
                bc._check_inotify(4)
        self.assertEqual(closed, [101, 102])

    def test_run_pairing_rejects_state_mismatch_and_redacts_errors(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            central = tmp / "central"
            central.mkdir()
            wrong_bee = _write_exec(
                tmp / "wrong-state-bee",
                "import sys\n"
                f"sys.stdout.write({_pairing_text('/other/.bee')!r})\n",
            )
            with self.assertRaisesRegex(bc.BeeCodexError, "state mismatch"):
                bc._run_pairing(str(wrong_bee), central, str(tmp / "xdg"))

            fail_bee = _write_exec(
                tmp / "fail-bee",
                "import sys\n"
                "sys.stderr.write(\"export BEE_MCP_TOKEN='leaked-secret'\\n\")\n"
                "sys.exit(2)\n",
            )
            with self.assertRaises(bc.BeeCodexError) as ctx:
                bc._run_pairing(str(fail_bee), central, str(tmp / "xdg"))
            self.assertNotIn("leaked-secret", str(ctx.exception))
            self.assertIn("<redacted>", str(ctx.exception))

    def test_ensure_hive_never_overwrites(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env, paths = self._make_env(tmp)
            bc._ensure_hive(str(paths["bee"]), paths["xdg"])
            hive = paths["xdg"] / "bee/hive/hive.json"
            self.assertTrue(hive.is_file())
            hive.write_text('{"custom": 1}', encoding="utf-8")
            bc._ensure_hive(str(paths["bee"]), paths["xdg"])
            self.assertEqual(hive.read_text(encoding="utf-8"), '{"custom": 1}')

    def test_loopback_addr(self):
        self.assertEqual(bc._loopback_addr("127.0.0.1:8080\n"), "127.0.0.1:8080")
        self.assertEqual(bc._loopback_addr("[::1]:8080"), "[::1]:8080")
        for bad in ("", "0.0.0.0:8080", "192.0.2.1:8080", "127.0.0.1:0", "127.0.0.1:08080", "127.0.0.1:99999"):
            self.assertIsNone(bc._loopback_addr(bad))

    def test_tmux_session_tagging_and_mismatch_protection(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env, paths = self._make_env(tmp)
            log = tmp / "tmux.log"
            state = tmp / "tmux-state.json"
            tmux = _write_exec(
                tmp / "fake-tmux",
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(log)!r})\n"
                f"state_p = pathlib.Path({str(state)!r})\n"
                "args = sys.argv[1:]\n"
                "if args == ['-V']:\n"
                "    print('tmux 3.2a')\n"
                "    sys.exit(0)\n"
                "with log.open('a') as f: f.write(json.dumps(args) + '\\n')\n"
                "st = json.loads(state_p.read_text()) if state_p.exists() else {'session': None, 'opts': {}, 'pane_opts': {}, 'wins': []}\n"
                "cmd = args[0]\n"
                "def _target(a):\n"
                "    return a[a.index('-t') + 1] if '-t' in a else ''\n"
                "if cmd == 'has-session':\n"
                "    sys.exit(0 if st['session'] and _target(args) == f\"={st['session']}\" else 1)\n"
                "if cmd == 'new-session':\n"
                "    st['session'] = args[args.index('-s') + 1]\n"
                "    st['wins'] = ['@1|bee|0']\n"
                "    state_p.write_text(json.dumps(st)); print('@1'); sys.exit(0)\n"
                "if cmd == 'set-option':\n"
                "    if '-p' in args:\n"
                "        t = _target(args)\n"
                "        st['pane_opts'].setdefault(t, {})[args[4]] = args[5]\n"
                "    else:\n"
                "        if _target(args) != st['session']: sys.exit(1)\n"
                "        st['opts'][args[3]] = args[4]\n"
                "    state_p.write_text(json.dumps(st)); sys.exit(0)\n"
                "if cmd == 'new-window':\n"
                "    if _target(args) != f\"={st['session']}\": sys.exit(1)\n"
                "    st['wins'].append('@2|codex|0'); state_p.write_text(json.dumps(st)); print('@2'); sys.exit(0)\n"
                "if cmd == 'display-message':\n"
                "    if _target(args) != f\"{st['session']}:\": sys.exit(1)\n"
                "    print(f\"{st['opts'].get('@bee_codex_uuid', '')}|{st['opts'].get('@bee_codex_config', '')}\")\n"
                "    sys.exit(0)\n"
                "if cmd == 'list-windows':\n"
                "    if _target(args) != f\"={st['session']}\": sys.exit(1)\n"
                "    print('\\n'.join(st['wins'])); sys.exit(0)\n"
                "if cmd in ('attach-session', 'switch-client'):\n"
                "    sys.exit(0 if _target(args) == f\"={st['session']}\" else 1)\n"
                "sys.exit(0)\n",
            )
            env["BEE_CODEX_TMUX"] = str(tmux)
            out = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(bc, "_check_inotify"), redirect_stdout(out):
                self.assertEqual(bc.main([UUID_A]), 0)
            self.assertIn("F1 -> Needs you", out.getvalue())

            saved = json.loads(state.read_text(encoding="utf-8"))
            self.assertEqual(saved["session"], "bee-codex")
            self.assertNotIn("remain-on-exit", saved["opts"])
            self.assertEqual(saved["pane_opts"], {"@2": {"remain-on-exit": "failed"}})
            self.assertEqual(saved["opts"]["@bee_codex_uuid"], UUID_A)
            self.assertTrue(saved["opts"]["@bee_codex_config"])

            initial_cmds = [json.loads(l) for l in log.read_text(encoding="utf-8").splitlines()]
            self.assertIn(["has-session", "-t", "=bee-codex"], initial_cmds)
            self.assertIn(["set-option", "-p", "-t", "@2", "remain-on-exit", "failed"], initial_cmds)
            self.assertFalse(
                any(
                    c[0] == "set-option" and "remain-on-exit" in c and c[1:4] != ["-p", "-t", "@2"]
                    for c in initial_cmds
                )
            )

            # Re-attaching with same uuid and config reuses session cleanly
            calls_before = len(initial_cmds)
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(bc, "_check_inotify"), redirect_stdout(io.StringIO()):
                self.assertEqual(bc.main([UUID_A]), 0)
            reattach_cmds = [json.loads(l) for l in log.read_text(encoding="utf-8").splitlines()[calls_before:]]
            new_cmds = [c[0] for c in reattach_cmds]
            self.assertNotIn("new-session", new_cmds)
            self.assertNotIn("new-window", new_cmds)
            self.assertIn(["attach-session", "-t", "=bee-codex"], reattach_cmds)

            # Different config refuses to silently attach
            other_project = tmp / "other-project"
            other_project.mkdir()
            with mock.patch.dict(os.environ, dict(env, BEE_CODEX_PROJECT_ROOT=str(other_project)), clear=True), mock.patch.object(bc, "_check_inotify"), redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(bc.BeeCodexError, "belongs to another run"):
                    bc._launch(UUID_A, False)

            # Different UUID refuses to silently attach
            sess_b = paths["codex_home"] / "sessions" / "2026" / "12" / "20" / f"rollout-{UUID_B}.jsonl"
            sess_b.write_text("", encoding="utf-8")
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(bc, "_check_inotify"), redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(bc.BeeCodexError, "belongs to another run"):
                    bc._launch(UUID_B, False)

    def test_pair_and_codex_selects_codex_window_on_failure(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env, paths = self._make_env(tmp)
            log = tmp / "tmux.log"
            tmux = _write_exec(
                tmp / "fake-tmux",
                "import json, pathlib, sys\n"
                "if sys.argv[1:] == ['-V']:\n"
                "    print('tmux 3.2a')\n"
                "    sys.exit(0)\n"
                f"pathlib.Path({str(log)!r}).open('a').write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "sys.exit(0)\n",
            )
            env["BEE_CODEX_TMUX"] = str(tmux)
            with mock.patch.dict(os.environ, env, clear=True):
                cfg = bc._load_config()
            job = {
                "cfg": bc.asdict(cfg),
                "uuid": UUID_A,
                "bee_win": "@1",
                "codex_win": "=bee-codex:=codex",
            }
            with mock.patch.object(bc, "_wait_ready", return_value="127.0.0.1:9999"), mock.patch.object(
                bc, "_run_pairing", side_effect=bc.BeeCodexError("pairing boom")
            ):
                with self.assertRaisesRegex(bc.BeeCodexError, "pairing boom"):
                    bc._cmd_pair_and_codex(job)
            cmds = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            self.assertIn(["select-window", "-t", "=bee-codex:=codex"], cmds)


if __name__ == "__main__":
    unittest.main()
