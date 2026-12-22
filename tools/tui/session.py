"""PTY session driver for interactive Bee terminal testing."""
from __future__ import annotations

from dataclasses import dataclass
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import threading
import time
from typing import Iterable, Optional, Sequence, Tuple, Union

try:
    import pyte
except ImportError:
    pyte = None  # type: ignore[assignment]


@dataclass(frozen=True)
class Cell:
    """One rendered terminal cell with visual attributes."""

    char: str
    fg: str
    bg: str
    bold: bool = False
    italics: bool = False
    underscore: bool = False
    reverse: bool = False


@dataclass(frozen=True)
class ScreenSnapshot:
    """Immutable capture of the terminal buffer at one instant."""

    cols: int
    rows: int
    timestamp: float
    lines: Tuple[str, ...]
    cells: Tuple[Tuple[Cell, ...], ...]
    cursor_x: int
    cursor_y: int
    cursor_visible: bool
    name: str = ""

    def text(self) -> str:
        """Return plain screen text with one row per line."""
        return "\n".join(self.lines)

    def row(self, y: int) -> str:
        """Return 1-based row text."""
        if 1 <= y <= len(self.lines):
            return self.lines[y - 1]
        return ""


_NAMED_KEYS = {
    "enter": "\r",
    "return": "\r",
    "tab": "\t",
    "backtab": "\x1b[Z",
    "shift+tab": "\x1b[Z",
    "esc": "\x1b",
    "escape": "\x1b",
    "space": " ",
    "backspace": "\x7f",
    "delete": "\x1b[3~",
    "del": "\x1b[3~",
    "insert": "\x1b[2~",
    "up": "\x1b[A",
    "down": "\x1b[B",
    "right": "\x1b[C",
    "left": "\x1b[D",
    "home": "\x1b[H",
    "end": "\x1b[F",
    "pgup": "\x1b[5~",
    "pageup": "\x1b[5~",
    "pgdn": "\x1b[6~",
    "pagedown": "\x1b[6~",
    "f1": "\x1bOP",
    "f2": "\x1bOQ",
    "f3": "\x1bOR",
    "f4": "\x1bOS",
    "f5": "\x1b[15~",
    "f6": "\x1b[17~",
    "f7": "\x1b[18~",
    "f8": "\x1b[19~",
    "f9": "\x1b[20~",
    "f10": "\x1b[21~",
    "f11": "\x1b[23~",
    "f12": "\x1b[24~",
}

_MOD_CSI_NUM = {
    "up": ("1", "A"),
    "down": ("1", "B"),
    "right": ("1", "C"),
    "left": ("1", "D"),
    "home": ("1", "H"),
    "end": ("1", "F"),
    "pgup": ("5", "~"),
    "pageup": ("5", "~"),
    "pgdn": ("6", "~"),
    "pagedown": ("6", "~"),
    "delete": ("3", "~"),
    "f1": ("1", "P"),
    "f2": ("1", "Q"),
    "f3": ("1", "R"),
    "f4": ("1", "S"),
    "f5": ("15", "~"),
    "f6": ("17", "~"),
    "f7": ("18", "~"),
    "f8": ("19", "~"),
    "f9": ("20", "~"),
    "f10": ("21", "~"),
    "f11": ("23", "~"),
    "f12": ("24", "~"),
}


def encode_key(spec: str) -> bytes:
    """Encode a human-readable key specification into xterm escape bytes."""
    if not spec:
        raise ValueError("empty key specification")
    if len(spec) == 1:
        return spec.encode("utf-8")
    low = spec.lower()
    if low in _NAMED_KEYS:
        return _NAMED_KEYS[low].encode("utf-8")
    parts = [part.strip() for part in spec.split("+") if part.strip()]
    if len(parts) < 2:
        raise ValueError(f"unknown key specification: {spec!r}")
    mods = {part.lower() for part in parts[:-1]}
    base = parts[-1]
    base_low = base.lower()
    unknown = mods - {"ctrl", "alt", "shift"}
    if unknown:
        raise ValueError(f"unknown modifiers in key specification: {spec!r}")
    if base_low in _MOD_CSI_NUM:
        code = 1 + (1 if "shift" in mods else 0) + (2 if "alt" in mods else 0) + (4 if "ctrl" in mods else 0)
        prefix, suffix = _MOD_CSI_NUM[base_low]
        return f"\x1b[{prefix};{code}{suffix}".encode("ascii")
    if base_low == "tab" and mods == {"alt"}:
        return b"\x1b\t"
    if base_low == "enter" and mods == {"alt"}:
        return b"\x1b\r"
    if len(base) == 1:
        ch = base.upper() if "shift" in mods else base
        if "ctrl" in mods:
            ordinal = ord(ch.upper())
            if 64 <= ordinal <= 95:
                raw = bytes([ordinal - 64])
            elif ch == " ":
                raw = b"\x00"
            else:
                raise ValueError(f"unsupported ctrl key: {spec!r}")
        else:
            raw = ch.encode("utf-8")
        if "alt" in mods:
            return b"\x1b" + raw
        return raw
    raise ValueError(f"unsupported key combination: {spec!r}")


_MOUSE_BUTTONS = {
    "left": 0,
    "middle": 1,
    "right": 2,
    "wheel_up": 64,
    "wheel_down": 65,
}


def encode_mouse(
    x: int,
    y: int,
    button: str = "left",
    action: str = "click",
    shift: bool = False,
    alt: bool = False,
    ctrl: bool = False,
) -> bytes:
    """Encode an SGR 1006 mouse sequence at 1-based terminal coordinates."""
    if x < 1 or y < 1:
        raise ValueError(f"mouse coordinates must be >= 1, got ({x}, {y})")
    if button not in _MOUSE_BUTTONS:
        raise ValueError(f"unknown mouse button: {button!r}")
    code = _MOUSE_BUTTONS[button]
    if shift:
        code |= 4
    if alt:
        code |= 8
    if ctrl:
        code |= 16
    if action == "press":
        return f"\x1b[<{code};{x};{y}M".encode("ascii")
    if action == "release":
        return f"\x1b[<{code};{x};{y}m".encode("ascii")
    if action == "drag":
        return f"\x1b[<{code | 32};{x};{y}M".encode("ascii")
    if action == "click":
        if button in ("wheel_up", "wheel_down"):
            return f"\x1b[<{code};{x};{y}M".encode("ascii")
        return f"\x1b[<{code};{x};{y}M\x1b[<{code};{x};{y}m".encode("ascii")
    raise ValueError(f"unknown mouse action: {action!r}")


def _set_winsize(fd: int, cols: int, rows: int) -> None:
    packed = struct.pack("HHHH", rows, cols, 0, 0)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, packed)


class BeeTuiSession:
    """Live PTY session driving Bee with a synchronized pyte terminal buffer."""

    def __init__(
        self,
        command: Optional[Sequence[str]] = None,
        *,
        binary: Optional[str] = None,
        cwd: Optional[Union[str, Path]] = None,
        cols: int = 120,
        rows: int = 36,
        env: Optional[dict[str, str]] = None,
        isolated_workspace: bool = True,
        isolated_home: bool = False,
        term: str = "xterm-256color",
    ) -> None:
        self.cols = cols
        self.rows = rows
        self.term = term
        self._explicit_command = list(command) if command is not None else None
        self._binary = binary
        self._cwd = Path(cwd) if cwd is not None else None
        self._extra_env = dict(env or {})
        self._isolated_workspace = isolated_workspace
        self._isolated_home = isolated_home

        self._temp_dir: Optional[tempfile.TemporaryDirectory[str]] = None
        self.workspace_dir: Optional[Path] = None
        self.home_dir: Optional[Path] = None
        self._master_fd: Optional[int] = None
        self._proc: Optional[subprocess.Popen[bytes]] = None
        if pyte is None:
            raise RuntimeError("pyte is required for live PTY sessions (pip install pyte)")
        self._screen = pyte.Screen(cols, rows)
        self._stream = pyte.ByteStream(self._screen)
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._reader: Optional[threading.Thread] = None
        self._closed = False
        self._last_change = time.monotonic()
        self._frame_seq = 0
        self._raw_log = bytearray()

    def start(self) -> "BeeTuiSession":
        """Start the target process attached to a real PTY."""
        if self._proc is not None:
            return self
        if self._cwd is None and self._isolated_workspace:
            self._temp_dir = tempfile.TemporaryDirectory(prefix="bee-tui-")
            root = Path(self._temp_dir.name)
            self.workspace_dir = root / "workspace"
            self.workspace_dir.mkdir(parents=True, exist_ok=True)
            if self._isolated_home:
                self.home_dir = root / "home"
                self.home_dir.mkdir(parents=True, exist_ok=True)
        else:
            self.workspace_dir = self._cwd or Path.cwd()
            if self._isolated_home:
                self._temp_dir = tempfile.TemporaryDirectory(prefix="bee-tui-home-")
                self.home_dir = Path(self._temp_dir.name)

        if self._explicit_command is not None:
            cmd = list(self._explicit_command)
        else:
            exe = self._binary or shutil.which("bee")
            if not exe:
                raise FileNotFoundError("bee executable not found on PATH; pass binary=...")
            cmd = [exe]

        proc_env = os.environ.copy()
        proc_env["TERM"] = self.term
        proc_env["COLORTERM"] = "truecolor"
        if self.home_dir is not None:
            proc_env["HOME"] = str(self.home_dir)
            proc_env["XDG_CONFIG_HOME"] = str(self.home_dir / ".config")
            proc_env["XDG_CACHE_HOME"] = str(self.home_dir / ".cache")
            proc_env["XDG_DATA_HOME"] = str(self.home_dir / ".local" / "share")
        proc_env.update(self._extra_env)

        master_fd, slave_fd = pty.openpty()
        _set_winsize(slave_fd, self.cols, self.rows)
        self._master_fd = master_fd
        try:
            self._proc = subprocess.Popen(
                cmd,
                cwd=str(self.workspace_dir),
                env=proc_env,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                start_new_session=True,
                close_fds=True,
            )
        finally:
            os.close(slave_fd)

        self._reader = threading.Thread(target=self._read_loop, name="bee-tui-reader", daemon=True)
        self._reader.start()
        return self

    def __enter__(self) -> "BeeTuiSession":
        return self.start()

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def _read_loop(self) -> None:
        assert self._master_fd is not None
        fd = self._master_fd
        while not self._closed:
            try:
                ready, _, _ = select.select([fd], [], [], 0.05)
            except (OSError, ValueError):
                break
            if not ready:
                if self._proc is not None and self._proc.poll() is not None:
                    break
                continue
            try:
                chunk = os.read(fd, 16384)
            except OSError:
                break
            if not chunk:
                break
            with self._cond:
                self._raw_log.extend(chunk)
                if len(self._raw_log) > 2_000_000:
                    del self._raw_log[: len(self._raw_log) - 1_000_000]
                self._stream.feed(chunk)
                self._last_change = time.monotonic()
                self._frame_seq += 1
                self._cond.notify_all()

    @property
    def alive(self) -> bool:
        """Return whether the child process is still running."""
        return self._proc is not None and self._proc.poll() is None

    @property
    def exit_code(self) -> Optional[int]:
        """Return child process exit code or None if still running."""
        return None if self._proc is None else self._proc.poll()

    def send_raw(self, data: bytes) -> None:
        """Write raw bytes to the PTY master."""
        if self._master_fd is None:
            raise RuntimeError("session has not been started")
        os.write(self._master_fd, data)

    def key(self, spec: str, *, settle_ms: int = 40) -> None:
        """Send a named or modified key press."""
        self.send_raw(encode_key(spec))
        if settle_ms > 0:
            time.sleep(settle_ms / 1000.0)

    def keys(self, specs: Iterable[str], *, delay_ms: int = 50) -> None:
        """Send a sequence of keys with a short gap between each."""
        for spec in specs:
            self.key(spec, settle_ms=delay_ms)

    def type_text(self, text: str, *, delay_ms: int = 10) -> None:
        """Type literal characters into the terminal."""
        for ch in text:
            self.send_raw(ch.encode("utf-8"))
            if delay_ms > 0:
                time.sleep(delay_ms / 1000.0)

    def paste(self, text: str, *, settle_ms: int = 60) -> None:
        """Send text using bracketed paste mode."""
        self.send_raw(b"\x1b[200~" + text.encode("utf-8") + b"\x1b[201~")
        if settle_ms > 0:
            time.sleep(settle_ms / 1000.0)

    def resize(self, cols: int, rows: int, *, settle_ms: int = 200) -> ScreenSnapshot:
        """Resize the PTY and pyte screen, notifying the child via SIGWINCH."""
        if self._master_fd is None:
            raise RuntimeError("session has not been started")
        with self._cond:
            prev_seq = self._frame_seq
            self.cols = cols
            self.rows = rows
            self._screen.resize(rows, cols)
        _set_winsize(self._master_fd, cols, rows)
        if self._proc is not None and self._proc.poll() is None:
            try:
                os.killpg(os.getpgid(self._proc.pid), signal.SIGWINCH)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 2.0
        with self._cond:
            while self._frame_seq == prev_seq and time.monotonic() < deadline:
                self._cond.wait(timeout=0.05)
        if settle_ms > 0:
            self.wait_idle(quiet_ms=settle_ms, timeout=max(2.0, settle_ms / 1000.0 + 1.0))
        return self.snapshot()

    def snapshot(self, name: str = "") -> ScreenSnapshot:
        """Return an immutable snapshot of the current rendered terminal grid."""
        with self._lock:
            lines = tuple(self._screen.display)
            cells_rows = []
            for y in range(self.rows):
                row_buf = self._screen.buffer[y]
                row_cells = []
                for x in range(self.cols):
                    ch = row_buf[x]
                    row_cells.append(
                        Cell(
                            char=ch.data or " ",
                            fg=str(ch.fg),
                            bg=str(ch.bg),
                            bold=bool(ch.bold),
                            italics=bool(ch.italics),
                            underscore=bool(ch.underscore),
                            reverse=bool(ch.reverse),
                        )
                    )
                cells_rows.append(tuple(row_cells))
            cursor = self._screen.cursor
            return ScreenSnapshot(
                cols=self.cols,
                rows=self.rows,
                timestamp=time.monotonic(),
                lines=lines,
                cells=tuple(cells_rows),
                cursor_x=cursor.x + 1,
                cursor_y=cursor.y + 1,
                cursor_visible=not bool(cursor.hidden),
                name=name,
            )

    def wait_idle(self, *, quiet_ms: int = 200, timeout: float = 5.0) -> ScreenSnapshot:
        """Wait until terminal output stays quiet for quiet_ms."""
        deadline = time.monotonic() + timeout
        quiet_s = quiet_ms / 1000.0
        with self._cond:
            while True:
                now = time.monotonic()
                elapsed = now - self._last_change
                if elapsed >= quiet_s or now >= deadline:
                    break
                wait_for = min(quiet_s - elapsed, deadline - now)
                self._cond.wait(timeout=max(0.01, wait_for))
        return self.snapshot()

    def wait_for(
        self,
        needle: str,
        *,
        timeout: float = 10.0,
        regex: bool = False,
        quiet_ms: int = 80,
    ) -> ScreenSnapshot:
        """Wait until needle appears on screen, returning the settled snapshot."""
        pattern = re.compile(needle) if regex else None
        deadline = time.monotonic() + timeout
        while True:
            snap = self.snapshot()
            body = snap.text()
            matched = bool(pattern.search(body)) if pattern is not None else (needle in body)
            if matched:
                if quiet_ms > 0:
                    return self.wait_idle(quiet_ms=quiet_ms, timeout=min(2.0, max(0.2, deadline - time.monotonic())))
                return snap
            if not self.alive:
                time.sleep(0.1)
                snap = self.snapshot()
                body = snap.text()
                if (bool(pattern.search(body)) if pattern is not None else (needle in body)):
                    return snap
                raise RuntimeError(
                    f"process exited with code {self.exit_code} while waiting for {needle!r}; screen:\n{body}"
                )
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(
                    f"timed out after {timeout:.1f}s waiting for {needle!r} "
                    f"(alive={self.alive}, exit={self.exit_code}); screen:\n{body}"
                )
            with self._cond:
                self._cond.wait(timeout=min(0.1, remaining))

    def wait_gone(self, needle: str, *, timeout: float = 10.0) -> ScreenSnapshot:
        """Wait until needle disappears from the screen."""
        deadline = time.monotonic() + timeout
        while True:
            snap = self.snapshot()
            body = snap.text()
            if needle not in body:
                return snap
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"timed out after {timeout:.1f}s waiting for {needle!r} to vanish:\n{body}")
            with self._cond:
                self._cond.wait(timeout=min(0.1, remaining))

    def _resolve_target(
        self,
        target: Union[str, Tuple[int, int]],
        *,
        occurrence: int = 0,
        region: Optional[Tuple[int, int, int, int]] = None,
    ) -> Tuple[int, int]:
        if isinstance(target, tuple):
            return target
        from .inspect import find_text_matches

        snap = self.snapshot()
        matches = find_text_matches(snap, target, region=region)
        if not matches:
            raise LookupError(f"target text {target!r} not found on screen:\n{snap.text()}")
        if occurrence < 0:
            occurrence = len(matches) + occurrence
        if occurrence < 0 or occurrence >= len(matches):
            raise IndexError(f"occurrence {occurrence} out of range for {len(matches)} matches of {target!r}")
        match = matches[occurrence]
        return match.center_x, match.y

    def _wait_after_input(self, prev_seq: int, settle_ms: int, *, timeout: float = 2.0) -> None:
        if settle_ms <= 0:
            return
        response_wait = min(0.4, max(0.15, settle_ms / 1000.0))
        deadline = time.monotonic() + response_wait
        with self._cond:
            while self._frame_seq == prev_seq and time.monotonic() < deadline:
                self._cond.wait(timeout=0.02)
        self.wait_idle(quiet_ms=settle_ms, timeout=timeout)

    def click(
        self,
        target: Union[str, Tuple[int, int]],
        *,
        button: str = "left",
        occurrence: int = 0,
        region: Optional[Tuple[int, int, int, int]] = None,
        shift: bool = False,
        alt: bool = False,
        ctrl: bool = False,
        settle_ms: int = 120,
    ) -> Tuple[int, int]:
        """Click a target given as (x, y) coordinates or visible screen text."""
        x, y = self._resolve_target(target, occurrence=occurrence, region=region)
        with self._lock:
            prev_seq = self._frame_seq
        self.send_raw(encode_mouse(x, y, button=button, action="click", shift=shift, alt=alt, ctrl=ctrl))
        self._wait_after_input(prev_seq, settle_ms, timeout=2.0)
        return x, y

    def right_click(
        self,
        target: Union[str, Tuple[int, int]],
        *,
        occurrence: int = 0,
        region: Optional[Tuple[int, int, int, int]] = None,
        settle_ms: int = 120,
    ) -> Tuple[int, int]:
        """Right-click coordinates or visible text."""
        return self.click(target, button="right", occurrence=occurrence, region=region, settle_ms=settle_ms)

    def double_click(
        self,
        target: Union[str, Tuple[int, int]],
        *,
        occurrence: int = 0,
        region: Optional[Tuple[int, int, int, int]] = None,
        settle_ms: int = 120,
    ) -> Tuple[int, int]:
        """Double-click coordinates or visible text."""
        x, y = self._resolve_target(target, occurrence=occurrence, region=region)
        with self._lock:
            prev_seq = self._frame_seq
        seq = encode_mouse(x, y, button="left", action="click")
        self.send_raw(seq)
        time.sleep(0.05)
        self.send_raw(seq)
        self._wait_after_input(prev_seq, settle_ms, timeout=2.0)
        return x, y

    def scroll(self, target: Union[str, Tuple[int, int]], delta: int = 1, *, settle_ms: int = 80) -> None:
        """Scroll wheel up (delta < 0) or down (delta > 0) at target."""
        x, y = self._resolve_target(target)
        with self._lock:
            prev_seq = self._frame_seq
        button = "wheel_up" if delta < 0 else "wheel_down"
        for _ in range(abs(delta)):
            self.send_raw(encode_mouse(x, y, button=button, action="click"))
            time.sleep(0.02)
        self._wait_after_input(prev_seq, settle_ms, timeout=1.5)

    def drag(
        self,
        start: Union[str, Tuple[int, int]],
        end: Tuple[int, int],
        *,
        steps: int = 6,
        settle_ms: int = 120,
    ) -> None:
        """Drag with the left mouse button from start to end."""
        x1, y1 = self._resolve_target(start)
        x2, y2 = end
        with self._lock:
            prev_seq = self._frame_seq
        self.send_raw(encode_mouse(x1, y1, button="left", action="press"))
        for step in range(1, max(1, steps) + 1):
            frac = step / max(1, steps)
            cx = round(x1 + (x2 - x1) * frac)
            cy = round(y1 + (y2 - y1) * frac)
            self.send_raw(encode_mouse(cx, cy, button="left", action="drag"))
            time.sleep(0.015)
        self.send_raw(encode_mouse(x2, y2, button="left", action="release"))
        self._wait_after_input(prev_seq, settle_ms, timeout=2.0)

    def quit(self, *, timeout: float = 10.0) -> float:
        """Send Ctrl+Q and measure clean shutdown duration in seconds."""
        started = time.monotonic()
        if self._proc is not None and self._proc.poll() is None:
            try:
                self.key("Ctrl+Q", settle_ms=0)
            except OSError:
                pass
            try:
                self._proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                pass
        return time.monotonic() - started

    def close(self) -> None:
        """Terminate the process group, close the PTY, and remove temporary state."""
        self._closed = True
        if self._proc is not None and self._proc.poll() is None:
            try:
                os.killpg(os.getpgid(self._proc.pid), signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                self._proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(os.getpgid(self._proc.pid), signal.SIGKILL)
                except ProcessLookupError:
                    pass
                try:
                    self._proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    pass
        if self._master_fd is not None:
            try:
                os.close(self._master_fd)
            except OSError:
                pass
            self._master_fd = None
        if self._reader is not None and self._reader.is_alive():
            self._reader.join(timeout=1.0)
        if self._temp_dir is not None:
            self._temp_dir.cleanup()
            self._temp_dir = None
