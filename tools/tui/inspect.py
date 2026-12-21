"""Structured layout, window composition, and UX lint analysis for Bee terminal snapshots."""
from __future__ import annotations

from dataclasses import asdict, dataclass
import re
from typing import Dict, List, Optional, Tuple

from .session import ScreenSnapshot


@dataclass(frozen=True)
class TextMatch:
    """One match of text on a terminal grid in 1-based cell coordinates."""

    x: int
    y: int
    width: int
    text: str
    row_text: str

    @property
    def center_x(self) -> int:
        return self.x + max(0, (self.width - 1) // 2)


@dataclass(frozen=True)
class WindowRect:
    """Detected Bee floating window frame and its interior dimensions."""

    title: str
    x: int
    y: int
    width: int
    height: int
    interior_width: int
    interior_height: int
    has_bottom_border: bool
    has_controls: bool
    truncated_title: bool
    active: bool


@dataclass(frozen=True)
class CompositionIssue:
    """Automated UX or layout issue flagged on a captured screen."""

    code: str
    severity: str
    message: str
    x: Optional[int] = None
    y: Optional[int] = None
    width: Optional[int] = None
    height: Optional[int] = None


@dataclass(frozen=True)
class CompositionReport:
    """Full layout and composition audit for one screen snapshot."""

    name: str
    cols: int
    rows: int
    size_class: str
    top_bar_text: str
    has_start_menu_label: bool
    alert_badge: Optional[str]
    desktop_label: Optional[str]
    windows: Tuple[WindowRect, ...]
    selected_rows: Tuple[Tuple[int, str], ...]
    truncations: Tuple[Tuple[int, int, str], ...]
    has_more_overflow: bool
    has_help_hint: bool
    issues: Tuple[CompositionIssue, ...]

    def to_dict(self) -> Dict[str, object]:
        return asdict(self)


def size_class_for(cols: int, rows: int) -> str:
    """Return Bee's canonical responsive size class for cols x rows."""
    if cols >= 160 and rows >= 48:
        return "wide"
    if cols >= 120 and rows >= 36:
        return "standard"
    if cols >= 80 and rows >= 24:
        return "compact"
    return "narrow"


def find_text_matches(
    snapshot: ScreenSnapshot,
    needle: str,
    *,
    region: Optional[Tuple[int, int, int, int]] = None,
) -> List[TextMatch]:
    """Find all occurrences of needle on screen (1-based coordinates)."""
    matches: List[TextMatch] = []
    if not needle:
        return matches
    rx, ry, rw, rh = region if region is not None else (1, 1, snapshot.cols, snapshot.rows)
    y_min = max(1, ry)
    y_max = min(snapshot.rows, ry + rh - 1)
    for y in range(y_min, y_max + 1):
        line = snapshot.lines[y - 1]
        start = max(0, rx - 1)
        end = min(len(line), rx - 1 + rw)
        segment = line[start:end]
        pos = 0
        while True:
            idx = segment.find(needle, pos)
            if idx == -1:
                break
            matches.append(
                TextMatch(
                    x=start + idx + 1,
                    y=y,
                    width=len(needle),
                    text=needle,
                    row_text=line,
                )
            )
            pos = idx + max(1, len(needle))
    return matches


def _detect_windows(snapshot: ScreenSnapshot) -> List[WindowRect]:
    """Detect rounded Bee window frames (╭...╮ ... ╰...╯)."""
    windows: List[WindowRect] = []
    lines = snapshot.lines
    for y_idx, line in enumerate(lines):
        pos = 0
        while True:
            left = line.find("╭", pos)
            if left == -1:
                break
            right = line.find("╮", left + 1)
            if right == -1:
                pos = left + 1
                continue
            width = right - left + 1
            if width < 10:
                pos = right + 1
                continue
            header = line[left : right + 1]
            has_controls = any(sym in header for sym in ("×", "□", "−"))
            inner = header[1:-1]
            cleaned = re.sub(r"[−□◇×]", " ", inner)
            cleaned = cleaned.strip("─ ")
            title = re.sub(r"\s{2,}.*$", "", cleaned).strip()
            bottom_idx: Optional[int] = None
            valid_sides = True
            for scan_y in range(y_idx + 1, len(lines)):
                scan_line = lines[scan_y]
                if left < len(scan_line) and right < len(scan_line):
                    lch, rch = scan_line[left], scan_line[right]
                    if lch == "╰" and rch == "╯":
                        bottom_idx = scan_y
                        break
                    if lch != "│" or rch != "│":
                        valid_sides = False
                        break
            if not valid_sides and not has_controls:
                pos = right + 1
                continue
            if bottom_idx is None and not has_controls:
                pos = right + 1
                continue
            has_bottom = bottom_idx is not None
            height = (bottom_idx - y_idx + 1) if bottom_idx is not None else (len(lines) - y_idx)
            if height < 4 and not has_controls:
                pos = right + 1
                continue
            corner_cell = snapshot.cells[y_idx][left] if y_idx < len(snapshot.cells) and left < len(snapshot.cells[y_idx]) else None
            active = bool(corner_cell is not None and corner_cell.fg not in ("default", "white", "black"))
            windows.append(
                WindowRect(
                    title=title,
                    x=left + 1,
                    y=y_idx + 1,
                    width=width,
                    height=height,
                    interior_width=max(0, width - 2),
                    interior_height=max(0, height - 2 if has_bottom else height - 1),
                    has_bottom_border=has_bottom,
                    has_controls=has_controls,
                    truncated_title="…" in title,
                    active=active,
                )
            )
            pos = right + 1
    top_level: List[WindowRect] = []
    for candidate in windows:
        enclosed = any(
            other is not candidate
            and other.x < candidate.x
            and other.y < candidate.y
            and (other.x + other.width) > (candidate.x + candidate.width)
            and (other.y + other.height) > (candidate.y + candidate.height)
            for other in windows
        )
        if not enclosed:
            top_level.append(candidate)
    return top_level


def _parse_top_bar(line: str) -> Tuple[bool, Optional[str], Optional[str]]:
    has_bee = ("BEE ▾" in line) or ("BEE ▴" in line) or ("BEE" in line[:8])
    alert_match = re.search(r"(!\s+\d+\s+Needs you|!\s+Install failed|✓\s+Installed)", line)
    alert_badge = alert_match.group(1) if alert_match else None
    desktop_match = re.search(r"(Desktop\s+\d+[^▾]*▾)", line)
    desktop_label = desktop_match.group(1).strip() if desktop_match else None
    return has_bee, alert_badge, desktop_label


def analyze_screen(snapshot: ScreenSnapshot) -> CompositionReport:
    """Analyze composition, windows, truncation, overflow, and UX health."""
    top_bar = snapshot.row(1)
    has_bee, alert_badge, desktop_label = _parse_top_bar(top_bar)
    windows = _detect_windows(snapshot)

    selected_rows: List[Tuple[int, str]] = []
    truncations: List[Tuple[int, int, str]] = []
    for y_idx, line in enumerate(snapshot.lines):
        y = y_idx + 1
        stripped = line.strip()
        if "›" in line:
            selected_rows.append((y, stripped))
        col_pos = 0
        while True:
            idx = line.find("…", col_pos)
            if idx == -1:
                break
            truncations.append((y, idx + 1, stripped))
            col_pos = idx + 1

    full_text = snapshot.text()
    has_more = "F10 More" in full_text or " More " in full_text
    has_help = "? help" in full_text

    issues: List[CompositionIssue] = []
    if snapshot.rows >= 3 and not has_bee:
        issues.append(
            CompositionIssue(
                code="missing_top_bar",
                severity="warning",
                message="Top bar does not show the BEE menu entry.",
                x=1,
                y=1,
                width=snapshot.cols,
                height=1,
            )
        )
    if "…" in top_bar:
        issues.append(
            CompositionIssue(
                code="truncated_top_bar",
                severity="info",
                message=f"Top bar truncates text at {snapshot.cols}x{snapshot.rows}: {top_bar.strip()!r}",
                x=1,
                y=1,
                width=snapshot.cols,
                height=1,
            )
        )

    for win in windows:
        if not win.has_bottom_border:
            issues.append(
                CompositionIssue(
                    code="clipped_window_border",
                    severity="warning",
                    message=f"Window {win.title!r} at ({win.x},{win.y}) is missing its bottom border.",
                    x=win.x,
                    y=win.y,
                    width=win.width,
                    height=win.height,
                )
            )
        if win.truncated_title:
            issues.append(
                CompositionIssue(
                    code="truncated_window_title",
                    severity="info",
                    message=f"Window title truncated: {win.title!r}",
                    x=win.x,
                    y=win.y,
                    width=win.width,
                    height=1,
                )
            )
        if win.interior_width < 20 or win.interior_height < 5:
            issues.append(
                CompositionIssue(
                    code="cramped_window",
                    severity="warning",
                    message=(
                        f"Window {win.title!r} interior is cramped "
                        f"({win.interior_width}x{win.interior_height})."
                    ),
                    x=win.x,
                    y=win.y,
                    width=win.width,
                    height=win.height,
                )
            )
        # Inspect window interior rows for truncation in headers/footers.
        inner_top = win.y + 1
        inner_bottom = win.y + win.height - (2 if win.has_bottom_border else 1)
        if inner_top <= snapshot.rows:
            head_slice = snapshot.row(inner_top)[win.x : win.x + win.interior_width]
            if "…" in head_slice:
                issues.append(
                    CompositionIssue(
                        code="truncated_app_header",
                        severity="info",
                        message=f"App header truncated inside {win.title!r}: {head_slice.strip()!r}",
                        x=win.x + 1,
                        y=inner_top,
                        width=win.interior_width,
                        height=1,
                    )
                )
        if inner_bottom <= snapshot.rows and inner_bottom > inner_top:
            foot_slice = snapshot.row(inner_bottom)[win.x : win.x + win.interior_width]
            if "…" in foot_slice:
                issues.append(
                    CompositionIssue(
                        code="truncated_app_footer",
                        severity="warning",
                        message=f"App footer truncated inside {win.title!r}: {foot_slice.strip()!r}",
                        x=win.x + 1,
                        y=inner_bottom,
                        width=win.interior_width,
                        height=1,
                    )
                )

    return CompositionReport(
        name=snapshot.name,
        cols=snapshot.cols,
        rows=snapshot.rows,
        size_class=size_class_for(snapshot.cols, snapshot.rows),
        top_bar_text=top_bar.strip(),
        has_start_menu_label=has_bee,
        alert_badge=alert_badge,
        desktop_label=desktop_label,
        windows=tuple(windows),
        selected_rows=tuple(selected_rows),
        truncations=tuple(truncations),
        has_more_overflow=has_more,
        has_help_hint=has_help,
        issues=tuple(issues),
    )


def diff_snapshots(before: ScreenSnapshot, after: ScreenSnapshot) -> List[Tuple[int, str, str]]:
    """Return 1-based rows that changed between two snapshots."""
    changed: List[Tuple[int, str, str]] = []
    total = max(len(before.lines), len(after.lines))
    for idx in range(total):
        old = before.lines[idx] if idx < len(before.lines) else ""
        new = after.lines[idx] if idx < len(after.lines) else ""
        if old != new:
            changed.append((idx + 1, old, new))
    return changed
