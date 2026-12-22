"""Multi-node, multi-display, and multi-workspace Bee cluster test harness."""
from __future__ import annotations

from pathlib import Path
import tempfile
from typing import Dict, List, Optional, Tuple

from .session import BeeTuiSession


class BeeCluster:
    """Manages multiple isolated Bee nodes, displays, and workspaces sharing one hive."""

    def __init__(
        self,
        *,
        binary: Optional[str] = None,
        root_dir: Optional[Path] = None,
        env: Optional[Dict[str, str]] = None,
    ) -> None:
        self._binary = binary
        self._extra_env = dict(env or {})
        self._temp_dir: Optional[tempfile.TemporaryDirectory[str]] = None
        if root_dir is None:
            self._temp_dir = tempfile.TemporaryDirectory(prefix="bee-cluster-")
            self.root = Path(self._temp_dir.name)
        else:
            self.root = Path(root_dir)
            self.root.mkdir(parents=True, exist_ok=True)
        self.home_dir = self.root / "home"
        self.home_dir.mkdir(parents=True, exist_ok=True)
        self.workspaces: Dict[str, Path] = {}
        self.sessions: Dict[str, BeeTuiSession] = {}
        self._order: List[str] = []

    def __enter__(self) -> "BeeCluster":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def ensure_workspace(self, name: str) -> Path:
        """Create and return a named workspace folder inside the cluster root."""
        if name not in self.workspaces:
            folder = self.root / name
            folder.mkdir(parents=True, exist_ok=True)
            self.workspaces[name] = folder
        return self.workspaces[name]

    def start_display(
        self,
        label: str,
        workspace_name: str,
        *,
        cols: int = 120,
        rows: int = 36,
        env: Optional[Dict[str, str]] = None,
        wait_ready: bool = True,
        timeout: float = 20.0,
    ) -> BeeTuiSession:
        """Start a Bee display in workspace_name sharing the cluster's hive HOME."""
        if label in self.sessions:
            raise ValueError(f"display label already exists: {label!r}")
        folder = self.ensure_workspace(workspace_name)
        merged_env = dict(self._extra_env)
        merged_env["HOME"] = str(self.home_dir)
        if env:
            merged_env.update(env)
        session = BeeTuiSession(
            binary=self._binary,
            cwd=folder,
            cols=cols,
            rows=rows,
            env=merged_env,
            isolated_workspace=False,
            isolated_home=False,
        )
        session.start()
        self.sessions[label] = session
        self._order.append(label)
        if wait_ready:
            session.wait_for("BEE", timeout=timeout)
            session.wait_idle(quiet_ms=350)
        return session

    def quit_all(self, *, timeout: float = 10.0) -> Dict[str, Tuple[float, Optional[int]]]:
        """Cleanly quit all displays in reverse startup order with Ctrl+Q."""
        results: Dict[str, Tuple[float, Optional[int]]] = {}
        for label in reversed(self._order):
            session = self.sessions[label]
            elapsed = session.quit(timeout=timeout)
            results[label] = (round(elapsed, 3), session.exit_code)
        return results

    def close(self) -> None:
        """Stop all running displays and remove temporary cluster directories."""
        for label in reversed(self._order):
            self.sessions[label].close()
        self.sessions.clear()
        self._order.clear()
        if self._temp_dir is not None:
            self._temp_dir.cleanup()
            self._temp_dir = None
