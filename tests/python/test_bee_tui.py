"""Unit tests for the interactive Bee TUI test harness, layout inspector, and renderer."""
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest

from tools.tui import (
    BeeTuiSession,
    Cell,
    ScreenSnapshot,
    analyze_screen,
    diff_snapshots,
    encode_key,
    encode_mouse,
    find_text_matches,
    render_comparison_sheet,
    render_png,
)

HAS_PYTE = importlib.util.find_spec("pyte") is not None
HAS_PIL = importlib.util.find_spec("PIL") is not None


def make_snapshot(lines, *, name="sample", fg_map=None):
    rows = len(lines)
    cols = max((len(line) for line in lines), default=1)
    padded = tuple(line.ljust(cols) for line in lines)
    cells = []
    for y, line in enumerate(padded):
        row = []
        for x, ch in enumerate(line):
            fg = (fg_map or {}).get((x + 1, y + 1), "default")
            row.append(Cell(char=ch, fg=fg, bg="default"))
        cells.append(tuple(row))
    return ScreenSnapshot(
        cols=cols,
        rows=rows,
        timestamp=0.0,
        lines=padded,
        cells=tuple(cells),
        cursor_x=1,
        cursor_y=1,
        cursor_visible=False,
        name=name,
    )


class BeeTuiHarnessTests(unittest.TestCase):
    def test_encode_key_supports_named_and_modified_keys(self):
        self.assertEqual(encode_key("Enter"), b"\r")
        self.assertEqual(encode_key("Esc"), b"\x1b")
        self.assertEqual(encode_key("F1"), b"\x1bOP")
        self.assertEqual(encode_key("F4"), b"\x1bOS")
        self.assertEqual(encode_key("F10"), b"\x1b[21~")
        self.assertEqual(encode_key("Shift+F10"), b"\x1b[21;2~")
        self.assertEqual(encode_key("Ctrl+Q"), b"\x11")
        self.assertEqual(encode_key("Ctrl+W"), b"\x17")
        self.assertEqual(encode_key("Alt+Tab"), b"\x1b\t")
        self.assertEqual(encode_key("a"), b"a")
        with self.assertRaises(ValueError):
            encode_key("UnknownKey")

    def test_encode_mouse_sgr_sequences(self):
        self.assertEqual(encode_mouse(12, 5, "left", "click"), b"\x1b[<0;12;5M\x1b[<0;12;5m")
        self.assertEqual(encode_mouse(12, 5, "right", "click"), b"\x1b[<2;12;5M\x1b[<2;12;5m")
        self.assertEqual(encode_mouse(12, 5, "wheel_down", "click"), b"\x1b[<65;12;5M")
        self.assertEqual(encode_mouse(12, 5, "left", "drag"), b"\x1b[<32;12;5M")
        with self.assertRaises(ValueError):
            encode_mouse(0, 5)

    def test_find_text_and_analyze_screen_composition(self):
        snap = make_snapshot(
            [
                " BEE ▾  Needs you                     ! 1 Needs you  Desktop 1 · demo ▾ ",
                "                                                                        ",
                "  ╭─ Needs you ────────────────────────────────────────── −  □  × ╮     ",
                "  │ NEEDS YOU                                     1 pending · 1   │     ",
                "  │›◷ Allow Docker network…                                  Bee  │     ",
                "  │  Approve   Deny   Enter Open   F10 More               ? help  │     ",
                "  ╰───────────────────────────────────────────────────────────────╯     ",
            ],
            fg_map={(3, 3): "61afef"},
        )
        matches = find_text_matches(snap, "Approve")
        self.assertEqual(len(matches), 1)
        self.assertEqual(matches[0].y, 6)
        self.assertEqual(matches[0].text, "Approve")

        report = analyze_screen(snap)
        self.assertEqual(report.size_class, "narrow")
        self.assertTrue(report.has_start_menu_label)
        self.assertEqual(report.alert_badge, "! 1 Needs you")
        self.assertEqual(report.desktop_label, "Desktop 1 · demo ▾")
        self.assertEqual(len(report.windows), 1)
        win = report.windows[0]
        self.assertEqual(win.title, "Needs you")
        self.assertTrue(win.has_bottom_border)
        self.assertTrue(win.has_controls)
        self.assertTrue(win.active)
        self.assertEqual(len(report.selected_rows), 1)
        self.assertEqual(len(report.truncations), 1)
        self.assertTrue(report.has_more_overflow)
        self.assertTrue(report.has_help_hint)

    def test_diff_snapshots_reports_changed_rows(self):
        before = make_snapshot(["line one", "line two"])
        after = make_snapshot(["line one", "line TWO"])
        self.assertEqual(diff_snapshots(before, after), [(2, "line two", "line TWO")])

    @unittest.skipUnless(HAS_PIL, "Pillow not installed")
    def test_render_png_and_comparison_sheet(self):
        snap = make_snapshot(
            [
                " BEE ▾  Agents                      Desktop 1 · demo ▾ ",
                "  ╭─ Agents ──────────────────────────── −  □  × ╮     ",
                "  │ AGENTS                              0 active │     ",
                "  │›codex-docker-worker                  Docker  │     ",
                "  ╰──────────────────────────────────────────────╯     ",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "shot.png"
            img = render_png(snap, out, annotate=True)
            self.assertTrue(out.is_file())
            self.assertGreater(img.width, 100)
            self.assertGreater(img.height, 80)

            sheet = Path(tmp) / "sheet.png"
            sheet_img = render_comparison_sheet([snap, snap], sheet, columns=2)
            self.assertTrue(sheet.is_file())
            self.assertGreater(sheet_img.width, img.width)

    @unittest.skipUnless(HAS_PYTE, "pyte not installed")
    def test_live_pty_session_wait_key_and_resize(self):
        script = (
            "import sys; "
            "sys.stdout.write('\\x1b[2J\\x1b[HREADY\\n'); sys.stdout.flush(); "
            "line = sys.stdin.readline().strip(); "
            "sys.stdout.write('GOT:' + line + '\\n'); sys.stdout.flush()"
        )
        with BeeTuiSession(
            command=[sys.executable, "-u", "-c", script],
            cols=60,
            rows=16,
            isolated_workspace=True,
        ) as session:
            session.wait_for("READY", timeout=5.0)
            session.type_text("hello")
            session.key("Enter")
            snap = session.wait_for("GOT:hello", timeout=5.0)
            self.assertIn("GOT:hello", snap.text())
            resized = session.resize(80, 24, settle_ms=50)
            self.assertEqual((resized.cols, resized.rows), (80, 24))


    def test_cluster_prepares_shared_home_and_distinct_workspaces(self):
        from tools.tui import BeeCluster

        with BeeCluster() as cluster:
            alpha = cluster.ensure_workspace("alpha")
            beta = cluster.ensure_workspace("beta")
            self.assertTrue(cluster.home_dir.is_dir())
            self.assertTrue(alpha.is_dir())
            self.assertTrue(beta.is_dir())
            self.assertNotEqual(alpha, beta)
            self.assertEqual(alpha.parent, cluster.root)

    @unittest.skipUnless(HAS_PYTE and HAS_PIL, "pyte and Pillow required")
    def test_snapshot_from_ansi_preserves_colors_and_renders_png(self):
        from tools.tui import render_ansi_rows, snapshot_from_ansi

        rows = [
            "\x1b[38;2;245;185;66m BEE ▾ \x1b[0m Agents",
            " \x1b[1mSESSIONS\x1b[0m",
        ]
        snap = snapshot_from_ansi(rows, cols=30, name="ansi-test")
        self.assertEqual(snap.cells[0][1].fg, "f5b942")
        self.assertTrue(snap.cells[1][1].bold)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "ansi.png"
            render_ansi_rows(rows, out, cols=30, name="ansi-test")
            self.assertTrue(out.is_file())

    def test_cluster_env_isolates_xdg_directories(self) -> None:
        from tools.tui.cluster import BeeCluster

        with BeeCluster() as cluster:
            env = cluster.cluster_env({"BEE_THEME": "system"})
            self.assertEqual(env["HOME"], str(cluster.home_dir))
            self.assertEqual(env["XDG_CONFIG_HOME"], str(cluster.home_dir / ".config"))
            self.assertEqual(env["XDG_CACHE_HOME"], str(cluster.home_dir / ".cache"))
            self.assertEqual(env["XDG_DATA_HOME"], str(cluster.home_dir / ".local" / "share"))
            self.assertEqual(env["BEE_THEME"], "system")


if __name__ == "__main__":
    unittest.main()
