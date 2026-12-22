"""Interactive terminal test harness, layout inspector, and screenshot renderer for Bee."""
from .cluster import BeeCluster
from .inspect import (
    CompositionIssue,
    CompositionReport,
    TextMatch,
    WindowRect,
    analyze_screen,
    diff_snapshots,
    find_text_matches,
)
from .render import render_ansi_rows, render_comparison_sheet, render_png, snapshot_from_ansi
from .session import BeeTuiSession, Cell, ScreenSnapshot, encode_key, encode_mouse

__all__ = [
    "BeeCluster",
    "BeeTuiSession",
    "Cell",
    "CompositionIssue",
    "CompositionReport",
    "ScreenSnapshot",
    "TextMatch",
    "WindowRect",
    "analyze_screen",
    "diff_snapshots",
    "encode_key",
    "encode_mouse",
    "find_text_matches",
    "render_ansi_rows",
    "render_comparison_sheet",
    "render_png",
    "snapshot_from_ansi",
]
