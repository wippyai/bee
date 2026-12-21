#!/usr/bin/env python3
"""Launch Bee in tmux and resume a Codex thread paired over external MCP.

Usage:
    python3 tools/bee_codex.py <CODEX_THREAD_UUID>
    python3 tools/bee_codex.py --check <CODEX_THREAD_UUID>

Env overrides: BEE_CODEX_BEE, BEE_CODEX_PROJECT_ROOT, BEE_CODEX_CENTRAL,
BEE_CODEX_XDG_CONFIG_HOME, BEE_CODEX_CODEX, BEE_CODEX_TMUX, BEE_CODEX_RUN_DIR,
BEE_CODEX_SESSION, BEE_CODEX_READY_TIMEOUT.
"""
from __future__ import annotations

import argparse, ctypes, hashlib, ipaddress, json, os, re, shlex, shutil, signal
import stat, subprocess, sys, tempfile, threading, time, uuid
from dataclasses import asdict, dataclass
from pathlib import Path

TOKEN_ENV, PAIRING_NAME = "BEE_MCP_TOKEN", "Codex"
OPT_UUID, OPT_CFG = "@bee_codex_uuid", "@bee_codex_config"
_TOKEN_RE = re.compile(r"^[A-Za-z0-9+/=_.\-]{1,128}$")
_ACTION_RE = re.compile(r"^[A-Za-z0-9_:.\-]{1,128}$")
_EXPORT_RE = re.compile(r"^export BEE_MCP_TOKEN='([A-Za-z0-9+/=_.\-]{1,128})'$")
_JSON_FENCE_RE = re.compile(r"```json\s*\n(.*?)\n```", re.DOTALL)
_REDACT_RE = re.compile(r"BEE_MCP_TOKEN\s*=\s*(?:'[^']*'|\"[^\"]*\"|\S+)")


class BeeCodexError(RuntimeError):
    """Actionable failure without leaking credentials."""


@dataclass(frozen=True)
class Config:
    bee: str
    central: str
    project_root: str
    xdg_config_home: str
    run_dir: str | None
    session: str
    tmux: str
    codex: str
    ready_timeout: float
    orig_xdg: str | None
    orig_codex: str | None
    orig_path: str | None = None

    @property
    def key(self) -> str:
        raw = json.dumps([self.bee, self.central, self.project_root, self.xdg_config_home], separators=(",", ":"))
        return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]


@dataclass(frozen=True)
class Pairing:
    state: str
    action: str
    token: str


def _abs(raw: str | Path) -> Path:
    return Path(os.path.abspath(os.path.expanduser(str(raw))))


def _real(raw: str | Path) -> Path:
    return Path(os.path.realpath(os.path.expanduser(str(raw))))


def _validate_uuid(raw: str) -> str:
    value = raw.strip()
    try:
        parsed = uuid.UUID(value)
    except ValueError as exc:
        raise BeeCodexError(f"Invalid Codex thread UUID {raw!r}.") from exc
    if str(parsed) != value.lower():
        raise BeeCodexError(f"Invalid Codex thread UUID {raw!r}; expected canonical hyphenated form.")
    return str(parsed)


def _validate_state(state: str) -> str:
    if not (1 < len(state) <= 4096 and state.startswith("/") and "'" not in state
            and all(32 <= ord(c) != 127 for c in state)):
        raise BeeCodexError("Pairing output contained an invalid node state directory.")
    return state


def _validate_match(value: str, pattern: re.Pattern[str], label: str) -> str:
    if not pattern.fullmatch(value):
        raise BeeCodexError(f"Pairing output contained an invalid gateway {label}.")
    return value


def _redact(text: str, secret: str | None = None) -> str:
    cleaned = _REDACT_RE.sub("BEE_MCP_TOKEN=<redacted>", text)
    return cleaned.replace(secret, "<redacted>") if secret else cleaned


def _resolve_exe(raw: str | None, default: str, env_var: str) -> str:
    candidate = raw or default
    if os.sep in candidate:
        path = _abs(candidate)
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
        raise BeeCodexError(f"Executable not found or not executable: {path}. Set {env_var}.")
    found = shutil.which(candidate)
    if not found:
        raise BeeCodexError(f"Command {candidate!r} not found on PATH. Install it or set {env_var}.")
    return os.path.abspath(found)


def _env(mode: str = "clean", xdg: str | None = None, project: str | None = None,
         orig_xdg: str | None = None, orig_codex: str | None = None,
         orig_path: str | None = None) -> dict[str, str]:
    env = dict(os.environ)
    for k in (TOKEN_ENV, "BEE_PROJECT_ROOT", "CODEX_THREAD_ID"):
        env.pop(k, None)
    if orig_path is not None:
        env["PATH"] = orig_path
    if mode == "bee":
        assert xdg is not None
        env["XDG_CONFIG_HOME"] = xdg
        if project is not None:
            env["BEE_PROJECT_ROOT"] = project
    elif mode == "codex":
        for k in [k for k in env if k.startswith("BEE_CODEX_")]:
            env.pop(k, None)
        for k, v in (("XDG_CONFIG_HOME", orig_xdg), ("CODEX_HOME", orig_codex)):
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
    return env


def _load_config() -> Config:
    home = Path.home()
    state_root = home / ".local" / "state" / "bee-codex"
    bee_raw = _resolve_exe(
        os.environ.get("BEE_CODEX_BEE") or str(home / "wippy" / "bee-managedbuild" / "dist" / "bee-smoke"),
        "bee-smoke", "BEE_CODEX_BEE",
    )
    xdg_raw = os.environ.get("BEE_CODEX_XDG_CONFIG_HOME")
    run_raw = os.environ.get("BEE_CODEX_RUN_DIR")
    session = (os.environ.get("BEE_CODEX_SESSION") or "bee-codex").strip()
    if not session or any(ch in session for ch in ":.\t\r\n"):
        raise BeeCodexError(f"Invalid tmux session name {session!r}.")
    timeout_raw = os.environ.get("BEE_CODEX_READY_TIMEOUT")
    try:
        timeout = float(timeout_raw) if timeout_raw else 60.0
    except ValueError as exc:
        raise BeeCodexError(f"Invalid BEE_CODEX_READY_TIMEOUT: {timeout_raw!r}.") from exc
    if timeout <= 0:
        raise BeeCodexError("BEE_CODEX_READY_TIMEOUT must be positive.")
    return Config(
        bee=str(_real(bee_raw)),
        central=str(_real(os.environ.get("BEE_CODEX_CENTRAL") or home / "wippy" / "bee-central")),
        project_root=str(_real(os.environ.get("BEE_CODEX_PROJECT_ROOT") or home / "wippy" / "bee-refactor")),
        xdg_config_home=str(_abs(xdg_raw or state_root / "config")),
        run_dir=str(_abs(run_raw)) if run_raw else (None if xdg_raw else str(_abs(state_root / "run"))),
        session=session,
        tmux=_resolve_exe(os.environ.get("BEE_CODEX_TMUX"), "tmux", "BEE_CODEX_TMUX"),
        codex=_resolve_exe(os.environ.get("BEE_CODEX_CODEX"), "codex", "BEE_CODEX_CODEX"),
        ready_timeout=timeout,
        orig_xdg=os.environ.get("XDG_CONFIG_HOME"),
        orig_codex=os.environ.get("CODEX_HOME"),
        orig_path=os.environ.get("PATH"),
    )


def _check_inotify(count: int = 4) -> None:
    if not sys.platform.startswith("linux"):
        return
    libc = ctypes.CDLL(None, use_errno=True)
    init = getattr(libc, "inotify_init1", None)
    use_flags = init is not None
    init = init or libc.inotify_init
    init.argtypes = [ctypes.c_int] if use_flags else []
    init.restype = ctypes.c_int
    fds: list[int] = []
    try:
        for _ in range(count):
            ctypes.set_errno(0)
            fd = init(getattr(os, "O_CLOEXEC", 0)) if use_flags else init()
            if fd < 0:
                raise BeeCodexError(
                    f"inotify check failed ({len(fds)}/{count} instances: {os.strerror(ctypes.get_errno())}). "
                    "Increase fs.inotify.max_user_instances or close unused watchers."
                )
            fds.append(fd)
    finally:
        for fd in fds:
            try:
                os.close(fd)
            except OSError:
                pass


def _find_codex_session(codex_home: Path, thread_uuid: str) -> Path:
    sessions = codex_home / "sessions"
    if not sessions.is_dir():
        raise BeeCodexError(f"Codex sessions directory missing: {sessions}. Check CODEX_HOME.")
    pat = re.compile(rf"(?<![0-9a-f]){re.escape(thread_uuid)}(?![0-9a-f])", re.IGNORECASE)
    for root, _, names in os.walk(sessions):
        for name in names:
            if name.endswith((".jsonl", ".json")) and pat.search(name):
                candidate = Path(root) / name
                if candidate.is_file():
                    return candidate
    raise BeeCodexError(f"Saved Codex thread {thread_uuid} not found under {sessions}. Verify UUID or CODEX_HOME.")


def _check_hive_file(xdg: Path) -> Path:
    hive = xdg / "bee" / "hive" / "hive.json"
    if hive.exists() or hive.is_symlink():
        if not hive.is_file() or hive.stat().st_size == 0:
            raise BeeCodexError(f"Existing hive config is invalid or empty: {hive}. Refusing to overwrite.")
        try:
            data = json.loads(hive.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise BeeCodexError(f"Existing hive config is malformed JSON: {hive}. Refusing to overwrite.") from exc
        if not isinstance(data, dict):
            raise BeeCodexError(f"Existing hive config must be a JSON object: {hive}. Refusing to overwrite.")
    return hive


def _preflight(cfg: Config, thread_uuid: str) -> Path:
    import errno
    if sys.version_info < (3, 10):
        raise BeeCodexError(f"Python 3.10+ required; running {sys.version.split()[0]}.")
    project, central, xdg = Path(cfg.project_root), Path(cfg.central), Path(cfg.xdg_config_home)
    if not project.is_dir():
        raise BeeCodexError(f"Project root directory missing: {project}. Set BEE_CODEX_PROJECT_ROOT.")
    if project == Path(project.anchor):
        raise BeeCodexError(f"Project root must not be the filesystem root: {project}.")
    if central == Path(central.anchor):
        raise BeeCodexError(f"Central directory must not be the filesystem root: {central}.")
    if central == project or central in project.parents or project in central.parents:
        raise BeeCodexError(f"Central ({central}) and project root ({project}) must be separate directories.")
    central_state = central / ".bee"
    if central_state.is_symlink():
        raise BeeCodexError(f"Central state must not be a symlink: {central_state}. Refusing to follow.")
    run_target = Path(cfg.run_dir) if cfg.run_dir else Path(tempfile.gettempdir())
    for path, label in (
        (central, "Central directory"),
        (central_state, "Central state"),
        (xdg, "XDG config dir"),
        (run_target, "Run directory"),
    ):
        if path.exists() and not path.is_dir():
            raise BeeCodexError(f"{label} exists and is not a directory: {path}. Refusing to overwrite.")
        probe = path
        while not probe.exists():
            if probe.is_symlink():
                raise BeeCodexError(f"{label} contains a broken symlink: {probe}.")
            parent = probe.parent
            if parent == probe:
                break
            probe = parent
        if not probe.is_dir():
            raise BeeCodexError(f"{label} nearest existing ancestor is not a directory: {probe}.")
        if not os.access(probe, os.W_OK | os.X_OK):
            raise BeeCodexError(f"{label} nearest existing parent is not writable: {probe}.")
    _check_hive_file(xdg)
    try:
        res = subprocess.run([cfg.bee, "--help"], env=_env("bee", cfg.xdg_config_home), capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise BeeCodexError(f"Failed to run '{cfg.bee} --help': {exc}.") from exc
    if res.returncode != 0 or "--workspace" not in (res.stdout + res.stderr):
        raise BeeCodexError(f"Bee binary {cfg.bee} does not advertise '--workspace' in --help (exit {res.returncode}).")
    try:
        codex_res = subprocess.run(
            [cfg.codex, "resume", "--help"],
            env=_env("codex", orig_xdg=cfg.orig_xdg, orig_codex=cfg.orig_codex),
            capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise BeeCodexError(f"Failed to run '{cfg.codex} resume --help': {exc}.") from exc
    codex_help = codex_res.stdout + codex_res.stderr
    missing_flags = [
        flag for flag in ("--sandbox", "--ask-for-approval", "--cd")
        if not re.search(rf"(?<![A-Za-z0-9_-]){re.escape(flag)}(?![A-Za-z0-9_-])", codex_help)
    ]
    if codex_res.returncode != 0 or missing_flags:
        raise BeeCodexError(
            f"Codex binary {cfg.codex} 'resume --help' check failed "
            f"(exit {codex_res.returncode}, missing: {', '.join(missing_flags) or 'none'})."
        )
    try:
        tmux_res = subprocess.run([cfg.tmux, "-V"], env=_env(), capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise BeeCodexError(f"Failed to run '{cfg.tmux} -V': {exc}.") from exc
    tmux_out = (tmux_res.stdout + tmux_res.stderr).strip()
    tmux_match = re.search(r"\btmux\s+(\d+)\.(\d+)", tmux_out)
    if tmux_res.returncode != 0 or tmux_match is None:
        raise BeeCodexError(f"Could not determine tmux version from '{cfg.tmux} -V' (exit {tmux_res.returncode}, output {tmux_out!r}).")
    tmux_ver = (int(tmux_match.group(1)), int(tmux_match.group(2)))
    if tmux_ver < (3, 2):
        raise BeeCodexError(f"tmux >= 3.2 required; found {tmux_out!r} ({tmux_ver[0]}.{tmux_ver[1]}).")
    codex_home = _abs(cfg.orig_codex) if cfg.orig_codex else _abs(Path.home() / ".codex")
    session_file = _find_codex_session(codex_home, thread_uuid)
    transient_msgs = tuple(os.strerror(e).lower() for e in (errno.EMFILE, errno.ENFILE, errno.ENOMEM))
    deadline = time.monotonic() + 5.0
    while True:
        try:
            _check_inotify(4)
            break
        except BeeCodexError as exc:
            err = str(exc)
            transient = any(msg in err.lower() for msg in transient_msgs)
            if not transient or time.monotonic() >= deadline:
                if transient:
                    raise BeeCodexError(
                        f"{err} (retried for 5s; close other Bee/dev watchers or raise "
                        "fs.inotify.max_user_instances / fs.inotify.max_user_watches)."
                    ) from exc
                raise
            time.sleep(min(0.25, max(0.0, deadline - time.monotonic())))
    return session_file


def _ensure_hive(bee: str, xdg: Path) -> None:
    hive = _check_hive_file(xdg)
    if hive.exists():
        return
    xdg.mkdir(parents=True, exist_ok=True, mode=0o700)
    res = subprocess.run([bee, "hive", "init"], env=_env("bee", str(xdg)), capture_output=True, text=True)
    if res.returncode != 0:
        detail = _redact((res.stderr or res.stdout or "").strip())
        raise BeeCodexError(f"Failed to initialize Bee hive in {xdg} (exit {res.returncode})." + (f" {detail}" if detail else ""))
    if not (hive.is_file() and hive.stat().st_size > 0):
        raise BeeCodexError(f"'bee hive init' did not create {hive}. Check XDG_CONFIG_HOME support.")


def _loopback_addr(text: str) -> str | None:
    host, sep, port_s = text.strip().rpartition(":")
    if not sep or not port_s.isdigit():
        return None
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    elif ":" in host:
        return None
    try:
        ip, port = ipaddress.ip_address(host), int(port_s)
    except ValueError:
        return None
    return text.strip() if ip.is_loopback and 1 <= port <= 65535 and str(port) == port_s else None


def _tmux(tmux: str, args: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    res = subprocess.run([tmux, *args], env=_env(), capture_output=True, text=True)
    if check and res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()
        raise BeeCodexError(f"tmux failed ({' '.join(args[:2])}, exit {res.returncode})." + (f" {detail}" if detail else ""))
    return res


def _set_remain_on_exit(tmux: str, target: str) -> None:
    if target:
        _tmux(tmux, ["set-option", "-p", "-t", target, "remain-on-exit", "failed"], check=False)


def _resolve_codex_win(tmux: str, raw: object) -> str:
    if isinstance(raw, str) and raw:
        return raw
    pane = os.environ.get("TMUX_PANE", "").strip()
    if pane:
        _set_remain_on_exit(tmux, pane)
        res = _tmux(tmux, ["display-message", "-p", "-t", pane, "#{window_id}"], check=False)
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
    return ""


def _tmux_attach(tmux: str, session: str) -> int:
    subcmd = "switch-client" if os.environ.get("TMUX") else "attach-session"
    res = subprocess.run([tmux, subcmd, "-t", f"={session}"], env=_env())
    if res.returncode != 0:
        print(f"bee-codex: could not attach. Run: tmux attach-session -t {session}", file=sys.stderr)
    return res.returncode


def _wait_ready(central: Path, timeout: float, tmux: str, bee_win: str) -> str:
    addr_file = central / ".bee" / "gateway.addr"
    deadline = time.monotonic() + timeout
    while True:
        if addr_file.is_file():
            try:
                if endpoint := _loopback_addr(addr_file.read_text(encoding="utf-8")):
                    return endpoint
            except OSError:
                pass
        res = _tmux(tmux, ["display-message", "-p", "-t", bee_win, "#{pane_dead}"], check=False)
        if res.returncode != 0 or res.stdout.strip() == "1":
            raise BeeCodexError(f"Bee window {bee_win} exited before becoming ready. Inspect the 'bee' window.")
        if time.monotonic() >= deadline:
            raise BeeCodexError(f"Timed out after {timeout:.1f}s waiting for {addr_file}. Inspect the 'bee' window.")
        time.sleep(0.1)


def parse_pairing_output(text: str) -> Pairing:
    """Parse Bee MCP pairing output (one export line + json mcpServers.bee) without eval."""
    tokens = [m.group(1) for line in text.splitlines() if (m := _EXPORT_RE.fullmatch(line.strip()))]
    if len(tokens) != 1:
        raise BeeCodexError("Pairing output must contain exactly one valid BEE_MCP_TOKEN export line.")
    fence = _JSON_FENCE_RE.search(text)
    if fence is None:
        raise BeeCodexError("Pairing output missing ```json block.")
    try:
        payload = json.loads(fence.group(1))
    except json.JSONDecodeError as exc:
        raise BeeCodexError("Pairing output contained invalid JSON.") from exc
    servers = payload.get("mcpServers") if isinstance(payload, dict) else None
    bee_cfg = servers.get("bee") if isinstance(servers, dict) else None
    args = bee_cfg.get("args") if isinstance(bee_cfg, dict) else None
    if not (isinstance(args, list) and len(args) == 6 and all(isinstance(i, str) for i in args)
            and args[0] == "--state" and args[2:5] == ["mcp", "serve", "--action"]):
        raise BeeCodexError("Pairing JSON mcpServers.bee.args must be ['--state', dir, 'mcp', 'serve', '--action', id].")
    return Pairing(
        _validate_state(args[1]),
        _validate_match(args[5], _ACTION_RE, "action id"),
        _validate_match(tokens[0], _TOKEN_RE, "token"),
    )


def _run_pairing(bee: str, central: Path, xdg: str, orig_path: str | None = None) -> Pairing:
    proc = subprocess.Popen(
        [bee, "mcp", "connect", "--name", PAIRING_NAME], cwd=str(central),
        env=_env("bee", xdg, orig_path=orig_path), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1,
    )
    assert proc.stdout is not None and proc.stderr is not None
    err_buf: list[str] = []
    drain = threading.Thread(target=lambda: err_buf.extend(proc.stderr), daemon=True)  # type: ignore[arg-type]
    drain.start()
    lines, connected = [], False
    try:
        for line in proc.stdout:
            lines.append(line)
            s = line.strip()
            if not connected and s.startswith("Needs you:"):
                print(f"{s}\nIn the 'bee' window, press F1 -> Needs you to approve Codex.", flush=True)
            elif f"{PAIRING_NAME} is connected." in s:
                connected = True
        rc = proc.wait()
        drain.join(timeout=2.0)
    finally:
        proc.stdout.close()
        proc.stderr.close()
    if rc != 0:
        detail = _redact("".join(err_buf).strip())
        if not detail:
            detail = _redact(" | ".join(line.strip() for line in lines[-5:] if line.strip()))
        raise BeeCodexError(f"MCP pairing failed (exit {rc}). Press F1 -> Needs you in Bee to approve." + (f" {detail}" if detail else ""))
    pairing = parse_pairing_output("".join(lines))
    expected = _real(central / ".bee")
    if _real(pairing.state) != expected:
        raise BeeCodexError(f"Pairing state mismatch: got {pairing.state}, expected {expected}.")
    return pairing


def _create_token_file(token: str, run_dir: str | None) -> tuple[Path, Path]:
    if run_dir:
        run_path = Path(run_dir)
        if run_path.exists() and not run_path.is_dir():
            raise BeeCodexError(f"Run directory exists and is not a directory: {run_path}. Refusing to overwrite.")
        run_path.mkdir(parents=True, exist_ok=True, mode=0o700)
    sdir = Path(tempfile.mkdtemp(prefix="bee-codex-", dir=run_dir))
    os.chmod(sdir, 0o700)
    tfile = sdir / "mcp.token"
    fd = os.open(tfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="ascii") as handle:
            fd = -1
            handle.write(token)
    except Exception:
        if fd >= 0:
            os.close(fd)
        _cleanup_token_dir(sdir, tfile)
        raise
    return sdir, tfile


def _cleanup_token_dir(sdir: Path, tfile: Path) -> None:
    try:
        if tfile.exists() and not tfile.is_symlink():
            try:
                size = max(tfile.stat().st_size, 1)
                with open(tfile, "r+b", buffering=0) as handle:
                    handle.write(b"\x00" * size)
            except OSError:
                pass
            tfile.unlink(missing_ok=True)
    finally:
        shutil.rmtree(sdir, ignore_errors=True)


def _read_token_file(tfile: Path) -> str:
    pst = os.lstat(tfile.parent)
    if not stat.S_ISDIR(pst.st_mode) or pst.st_uid != os.getuid() or (pst.st_mode & 0o077):
        raise BeeCodexError("MCP bridge token directory must be owned by you with mode 0700.")
    fd = os.open(tfile, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or (st.st_mode & 0o077) or not 0 < st.st_size <= 256:
            raise BeeCodexError("MCP bridge token file must be a mode-0600 regular file owned by you.")
        raw = os.read(fd, 257)
    finally:
        os.close(fd)
    try:
        return _validate_match(raw.decode("ascii").strip(), _TOKEN_RE, "token")
    except UnicodeDecodeError as exc:
        raise BeeCodexError("MCP bridge token file is not valid ASCII.") from exc


def _build_codex_argv(codex: str, project: str, thread_uuid: str, bee: str, pairing: Pairing, tfile: Path) -> list[str]:
    bridge = [os.path.abspath(__file__), "--bridge", "--bee", bee, "--state", pairing.state, "--action", pairing.action, "--token-file", str(tfile)]
    args_toml = ", ".join(json.dumps(x, ensure_ascii=True) for x in bridge)
    override = f"mcp_servers.bee={{command={json.dumps(os.path.abspath(sys.executable), ensure_ascii=True)},args=[{args_toml}]}}"
    return [codex, "resume", thread_uuid, "-C", project, "-s", "danger-full-access", "-a", "never", "-c", override]


def _job_cmd(flag: str, payload: dict[str, object]) -> str:
    return shlex.join([os.path.abspath(sys.executable), os.path.abspath(__file__), flag, json.dumps(payload)])


def _cmd_pair_and_codex(job: dict[str, object]) -> int:
    cfg = Config(**job["cfg"])  # type: ignore[arg-type]
    thread_uuid, bee_win = _validate_uuid(str(job["uuid"])), str(job["bee_win"])
    codex_win = _resolve_codex_win(cfg.tmux, job.get("codex_win"))
    try:
        _wait_ready(Path(cfg.central), cfg.ready_timeout, cfg.tmux, bee_win)
        pairing = _run_pairing(cfg.bee, Path(cfg.central), cfg.xdg_config_home, cfg.orig_path)
    except BeeCodexError:
        if codex_win:
            _tmux(cfg.tmux, ["select-window", "-t", codex_win], check=False)
        raise
    sdir, tfile = _create_token_file(pairing.token, cfg.run_dir)
    child: subprocess.Popen[bytes] | None = None
    prev = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    def _fwd(signum: int, _frame: object) -> None:
        if child is not None and child.poll() is None:
            try:
                child.send_signal(signum)
            except OSError:
                pass
    try:
        for sig in prev:
            signal.signal(sig, _fwd)
        if codex_win:
            _tmux(cfg.tmux, ["select-window", "-t", codex_win], check=False)
        argv = _build_codex_argv(cfg.codex, cfg.project_root, thread_uuid, cfg.bee, pairing, tfile)
        child = subprocess.Popen(
            argv, cwd=cfg.project_root,
            env=_env("codex", orig_xdg=cfg.orig_xdg, orig_codex=cfg.orig_codex, orig_path=cfg.orig_path),
        )
        return child.wait()
    finally:
        for sig, handler in prev.items():
            signal.signal(sig, handler)  # type: ignore[arg-type]
        _cleanup_token_dir(sdir, tfile)


def _spawn_codex(cfg: Config, thread_uuid: str, bee_win: str) -> str:
    cmd = _job_cmd("--pair-and-codex", {"cfg": asdict(cfg), "uuid": thread_uuid, "bee_win": bee_win})
    codex_win = _tmux(cfg.tmux, ["new-window", "-d", "-t", f"={cfg.session}", "-n", "codex", "-c", cfg.project_root, "-P", "-F", "#{window_id}", cmd]).stdout.strip()
    if not codex_win:
        raise BeeCodexError("tmux new-window did not return a Codex window ID.")
    _set_remain_on_exit(cfg.tmux, codex_win)
    return codex_win


def _launch(thread_uuid: str, check_only: bool) -> int:
    thread_uuid = _validate_uuid(thread_uuid)
    cfg = _load_config()
    session_file = _preflight(cfg, thread_uuid)
    if check_only:
        print(f"OK: preflight passed for {thread_uuid} (session={session_file}, project={cfg.project_root}, central={cfg.central})")
        return 0
    Path(cfg.central).mkdir(parents=True, exist_ok=True)
    _ensure_hive(cfg.bee, Path(cfg.xdg_config_home))
    print(f"bee-codex: press F1 -> Needs you in Bee to approve '{PAIRING_NAME}' pairing.", flush=True)
    if _tmux(cfg.tmux, ["has-session", "-t", f"={cfg.session}"], check=False).returncode == 0:
        res = _tmux(cfg.tmux, ["display-message", "-p", "-t", f"{cfg.session}:", f"#{{{OPT_UUID}}}|#{{{OPT_CFG}}}"], check=False)
        parts = res.stdout.rstrip("\n").split("|", 1) if res.returncode == 0 else ["", ""]
        got_uuid, got_cfg = parts[0], parts[1] if len(parts) == 2 else ""
        if got_uuid != thread_uuid or got_cfg != cfg.key:
            raise BeeCodexError(f"tmux session {cfg.session!r} belongs to another run (uuid={got_uuid or '<none>'}, cfg={got_cfg or '<none>'}). Set BEE_CODEX_SESSION.")
        rows: list[tuple[str, str, str]] = []
        for line in _tmux(cfg.tmux, ["list-windows", "-t", f"={cfg.session}", "-F", "#{window_id}|#{window_name}|#{pane_dead}"]).stdout.splitlines():
            wid, sep1, rest = line.partition("|")
            name, sep2, dead = rest.rpartition("|")
            if sep1 and sep2:
                rows.append((wid, name, dead))
        bee_win = next((wid for wid, name, dead in rows if name == "bee" and dead != "1"), None)
        if not bee_win:
            raise BeeCodexError(f"tmux session {cfg.session!r} has no live 'bee' window. Inspect it before retrying.")
        codex_win = next((wid for wid, name, dead in rows if name == "codex" and dead != "1"), None)
        if codex_win:
            _tmux(cfg.tmux, ["select-window", "-t", codex_win], check=False)
        else:
            for wid, name, dead in rows:
                if name == "codex" and dead == "1":
                    _tmux(cfg.tmux, ["kill-window", "-t", wid], check=False)
            _spawn_codex(cfg, thread_uuid, bee_win)
            _tmux(cfg.tmux, ["select-window", "-t", bee_win], check=False)
        return _tmux_attach(cfg.tmux, cfg.session)
    bee_win = _tmux(cfg.tmux, ["new-session", "-d", "-s", cfg.session, "-n", "bee", "-c", cfg.central, "-P", "-F", "#{window_id}", _job_cmd("--run-bee", asdict(cfg))]).stdout.strip()
    if _tmux(cfg.tmux, ["has-session", "-t", f"={cfg.session}"], check=False).returncode != 0:
        raise BeeCodexError(f"tmux session {cfg.session!r} disappeared right after creation.")
    for opt, val in ((OPT_UUID, thread_uuid), (OPT_CFG, cfg.key)):
        _tmux(cfg.tmux, ["set-option", "-t", cfg.session, opt, val])
    _spawn_codex(cfg, thread_uuid, bee_win)
    _tmux(cfg.tmux, ["select-window", "-t", bee_win], check=False)
    return _tmux_attach(cfg.tmux, cfg.session)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="bee_codex.py", description="Launch Bee in tmux and resume a Codex thread over MCP.")
    p.add_argument("uuid", nargs="?", help="Existing Codex thread UUID to resume.")
    p.add_argument("--check", action="store_true", help="Run read-only preflight checks without launching.")
    p.add_argument("--run-bee", help=argparse.SUPPRESS)
    p.add_argument("--pair-and-codex", help=argparse.SUPPRESS)
    p.add_argument("--bridge", action="store_true", help=argparse.SUPPRESS)
    for opt in ("--bee", "--state", "--action", "--token-file"):
        p.add_argument(opt, help=argparse.SUPPRESS)
    a = p.parse_args(argv)
    try:
        if sum(map(bool, (a.run_bee, a.pair_and_codex, a.bridge))) > 1:
            raise BeeCodexError("Only one internal mode may be selected.")
        if a.bridge:
            if not (a.bee and a.state and a.action and a.token_file):
                raise BeeCodexError("--bridge requires --bee, --state, --action, and --token-file.")
            bee = _abs(a.bee)
            if not (bee.is_file() and os.access(bee, os.X_OK)):
                raise BeeCodexError(f"MCP bridge Bee executable missing or not executable: {bee}.")
            env = _env()
            env[TOKEN_ENV] = _read_token_file(_abs(a.token_file))
            os.execvpe(str(bee), [str(bee), "--state", _validate_state(a.state), "mcp", "serve", "--action", _validate_match(a.action, _ACTION_RE, "action id")], env)
        if a.run_bee:
            cfg = Config(**json.loads(a.run_bee))
            Path(cfg.central).mkdir(parents=True, exist_ok=True)
            res = subprocess.run([cfg.bee], cwd=cfg.central, env=_env("bee", cfg.xdg_config_home, cfg.project_root, orig_path=cfg.orig_path))
            if res.returncode != 0:
                print(f"bee-codex: Bee exited with status {res.returncode}.", file=sys.stderr, flush=True)
            return res.returncode
        if a.pair_and_codex:
            return _cmd_pair_and_codex(json.loads(a.pair_and_codex))
        if not a.uuid:
            raise BeeCodexError("Usage: python3 tools/bee_codex.py [--check] <CODEX_THREAD_UUID>")
        return _launch(a.uuid, a.check)
    except BeeCodexError as exc:
        print(f"bee-codex: {exc}", file=sys.stderr, flush=True)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
