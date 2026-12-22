"""CLI runner for declarative TUI scenarios and automated multi-size UX tours."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import sys
from typing import Any, Dict, List, Sequence, Tuple

import yaml

from .cluster import BeeCluster
from .inspect import CompositionReport, analyze_screen
from .render import render_comparison_sheet, render_png
from .session import BeeTuiSession, ScreenSnapshot

DEFAULT_SIZES: Tuple[Tuple[int, int], ...] = (
    (60, 18),
    (80, 24),
    (120, 36),
    (160, 48),
)


def save_capture(
    snapshot: ScreenSnapshot,
    out_dir: Path,
    stem: str,
    *,
    annotate: bool = False,
) -> CompositionReport:
    """Write .png, .txt, and .json composition artifacts for one snapshot."""
    out_dir.mkdir(parents=True, exist_ok=True)
    report = analyze_screen(snapshot)
    render_png(snapshot, out_dir / f"{stem}.png", annotate=annotate, report=report)
    numbered = "\n".join(f"{idx:02d} | {line}" for idx, line in enumerate(snapshot.lines, 1))
    (out_dir / f"{stem}.txt").write_text(numbered + "\n", encoding="utf-8")
    (out_dir / f"{stem}.json").write_text(json.dumps(report.to_dict(), indent=2) + "\n", encoding="utf-8")
    return report


def run_scenario(
    steps: Sequence[Dict[str, Any]],
    *,
    binary: str | None = None,
    cwd: str | None = None,
    out_dir: Path,
    cols: int = 120,
    rows: int = 36,
    isolated_workspace: bool = True,
) -> Dict[str, Any]:
    """Execute a declarative sequence of TUI interactions and assertions."""
    out_dir.mkdir(parents=True, exist_ok=True)
    reports: List[Dict[str, Any]] = []
    with BeeTuiSession(
        binary=binary,
        cwd=cwd,
        cols=cols,
        rows=rows,
        isolated_workspace=isolated_workspace,
    ) as bee:
        for index, step in enumerate(steps, 1):
            action = step.get("action")
            if action == "wait_for":
                bee.wait_for(
                    str(step["text"]),
                    timeout=float(step.get("timeout", 15.0)),
                    regex=bool(step.get("regex", False)),
                )
            elif action == "wait_gone":
                bee.wait_gone(str(step["text"]), timeout=float(step.get("timeout", 10.0)))
            elif action == "wait_idle":
                bee.wait_idle(quiet_ms=int(step.get("quiet_ms", 200)), timeout=float(step.get("timeout", 5.0)))
            elif action == "key":
                bee.key(str(step["key"]), settle_ms=int(step.get("settle_ms", 80)))
            elif action == "type":
                bee.type_text(str(step["text"]), delay_ms=int(step.get("delay_ms", 10)))
            elif action == "click":
                target = step["target"]
                if isinstance(target, list):
                    target = (int(target[0]), int(target[1]))
                bee.click(
                    target,
                    button=str(step.get("button", "left")),
                    occurrence=int(step.get("occurrence", 0)),
                )
            elif action == "double_click":
                target = step["target"]
                if isinstance(target, list):
                    target = (int(target[0]), int(target[1]))
                bee.double_click(target, occurrence=int(step.get("occurrence", 0)))
            elif action == "resize":
                bee.resize(int(step["cols"]), int(step["rows"]))
            elif action == "screenshot":
                stem = str(step.get("name", f"step-{index:02d}"))
                snap = bee.snapshot(stem)
                rep = save_capture(snap, out_dir, stem, annotate=bool(step.get("annotate", False)))
                reports.append(rep.to_dict())
            elif action == "assert_contains":
                snap = bee.snapshot()
                needle = str(step["text"])
                if needle not in snap.text():
                    raise AssertionError(f"step {index}: expected {needle!r} on screen:\n{snap.text()}")
            elif action == "assert_not_contains":
                snap = bee.snapshot()
                needle = str(step["text"])
                if needle in snap.text():
                    raise AssertionError(f"step {index}: unexpected {needle!r} on screen:\n{snap.text()}")
            elif action == "quit":
                elapsed = bee.quit(timeout=float(step.get("timeout", 10.0)))
                reports.append({"quit_seconds": round(elapsed, 3), "exit_code": bee.exit_code})
            else:
                raise ValueError(f"step {index}: unknown action {action!r}")
    summary = {"steps": len(steps), "reports": reports}
    (out_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return summary


def run_tour(
    *,
    binary: str | None = None,
    cwd: str | None = None,
    out_dir: Path,
    sizes: Sequence[Tuple[int, int]] = DEFAULT_SIZES,
    isolated_workspace: bool = True,
) -> Dict[str, Any]:
    """Walk core Bee surfaces across breakpoints, saving PNGs and an audit report."""
    out_dir.mkdir(parents=True, exist_ok=True)
    all_reports: List[CompositionReport] = []
    sheets: List[str] = []

    def capture_across_sizes(bee: BeeTuiSession, screen_name: str) -> None:
        snaps: List[ScreenSnapshot] = []
        for w, h in sizes:
            bee.resize(w, h, settle_ms=220)
            snap = bee.snapshot(f"{screen_name} ({w}x{h})")
            stem = f"{screen_name}-{w}x{h}"
            rep = save_capture(snap, out_dir / screen_name, stem, annotate=False)
            save_capture(snap, out_dir / screen_name, f"{stem}-annotated", annotate=True)
            all_reports.append(rep)
            snaps.append(snap)
        sheet_path = out_dir / f"sheet-{screen_name}.png"
        render_comparison_sheet(snaps, sheet_path, columns=2, annotate=True)
        sheets.append(str(sheet_path))
        bee.resize(120, 36, settle_ms=160)

    def open_from_start(bee: BeeTuiSession, label: str, expected: str) -> None:
        if "BEE ▴" not in bee.snapshot().row(1):
            bee.key("F1", settle_ms=180)
        bee.wait_for(label, timeout=5.0)
        bee.click(label)
        bee.wait_for(expected, timeout=10.0)
        bee.wait_idle(quiet_ms=240)

    with BeeTuiSession(
        binary=binary,
        cwd=cwd,
        cols=120,
        rows=36,
        isolated_workspace=isolated_workspace,
    ) as bee:
        bee.wait_for("BEE", timeout=15.0)
        bee.wait_idle(quiet_ms=500)

        if "BEE ▴" in bee.snapshot().row(1) or "Agents" in bee.snapshot().text():
            capture_across_sizes(bee, "02-start-menu")
            bee.key("Esc", settle_ms=160)
            bee.wait_idle(quiet_ms=220)
            capture_across_sizes(bee, "01-desktop")
        else:
            capture_across_sizes(bee, "01-desktop")
            bee.key("F1", settle_ms=180)
            bee.wait_for("Agents", timeout=5.0)
            capture_across_sizes(bee, "02-start-menu")
            bee.key("Esc", settle_ms=160)

        bee.key("F3", settle_ms=180)
        bee.wait_for("Desktop", timeout=5.0)
        capture_across_sizes(bee, "03-workspaces")
        bee.key("Esc", settle_ms=160)

        for slug, label, expected in (
            ("04-agents", "Agents", "SESSIONS"),
            ("05-needs-you", "Needs you", "NEEDS YOU"),
            ("06-settings", "Settings", "SETTINGS"),
            ("07-library", "Library", "LIBRARY"),
            ("08-processes", "Processes", "PROCESSES"),
            ("09-terminal", "Terminal", "Terminal"),
        ):
            open_from_start(bee, label, expected)
            capture_across_sizes(bee, slug)
            if slug == "04-agents":
                bee.click("Start agent")
                bee.wait_for("PROFILES", timeout=5.0)
                try:
                    bee.wait_gone("Loading profiles…", timeout=10.0)
                except TimeoutError:
                    pass
                bee.wait_idle(quiet_ms=260)
                capture_across_sizes(bee, "04b-profiles")
                if "New profile" in bee.snapshot().text():
                    bee.click("New profile")
                    bee.wait_idle(quiet_ms=300)
                    capture_across_sizes(bee, "04c-new-profile")
                    bee.key("Ctrl+P", settle_ms=200)
                    bee.wait_idle(quiet_ms=240)
                    capture_across_sizes(bee, "04d-new-profile-advanced")
                    bee.key("Esc", settle_ms=160)
                    bee.wait_idle(quiet_ms=200)
                bee.key("Esc", settle_ms=160)
                bee.wait_idle(quiet_ms=200)
            if slug == "05-needs-you":
                bee.key("u", settle_ms=180)
                bee.wait_for("YOUR ACCESS", timeout=5.0)
                capture_across_sizes(bee, "05b-your-access")
                bee.key("Esc", settle_ms=160)
                bee.wait_idle(quiet_ms=180)
            bee.key("Ctrl+W", settle_ms=220)
            bee.wait_idle(quiet_ms=220)

        quit_seconds = bee.quit(timeout=10.0)
        exit_code = bee.exit_code

    lines = [
        "# Bee Visual UX & Composition Tour",
        "",
        f"- Clean `Ctrl+Q` shutdown: `{quit_seconds:.2f}s` (exit `{exit_code}`)",
        f"- Captures: `{len(all_reports)}` across sizes `{', '.join(f'{w}x{h}' for w, h in sizes)}`",
        "",
        "## Summary Table",
        "",
        "| Screen | Size | Class | Windows | Truncations | Overflow (`More`) | Issues |",
        "| --- | --- | --- | ---: | ---: | :---: | ---: |",
    ]
    for rep in all_reports:
        lines.append(
            f"| {rep.name} | {rep.cols}x{rep.rows} | {rep.size_class} | "
            f"{len(rep.windows)} | {len(rep.truncations)} | {'yes' if rep.has_more_overflow else 'no'} | {len(rep.issues)} |"
        )
    lines.extend(["", "## Flagged Issues", ""])
    issue_count = 0
    for rep in all_reports:
        for issue in rep.issues:
            issue_count += 1
            lines.append(f"- **[{issue.severity}]** `{rep.name}` `{issue.code}`: {issue.message}")
    if issue_count == 0:
        lines.append("- No automated composition issues detected.")

    (out_dir / "ux_audit.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    payload = {
        "quit_seconds": round(quit_seconds, 3),
        "exit_code": exit_code,
        "sheets": sheets,
        "reports": [rep.to_dict() for rep in all_reports],
    }
    (out_dir / "ux_audit.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return payload


def run_cluster_tour(
    *,
    binary: str | None = None,
    out_dir: Path,
    cols: int = 120,
    rows: int = 36,
) -> Dict[str, Any]:
    """Exercise cross-node, multi-display, and multi-workspace setups live."""
    out_dir.mkdir(parents=True, exist_ok=True)
    reports: List[CompositionReport] = []
    snaps: List[ScreenSnapshot] = []
    checks: Dict[str, bool] = {}

    def record(session: BeeTuiSession, stem: str, title: str) -> ScreenSnapshot:
        snap = session.snapshot(title)
        rep = save_capture(snap, out_dir, stem, annotate=True)
        reports.append(rep)
        snaps.append(snap)
        return snap

    with BeeCluster(binary=binary) as cluster:
        extra_ws = cluster.ensure_workspace("gamma")

        alpha_d1 = cluster.start_display("alpha-d1", "alpha", cols=cols, rows=rows)
        if "BEE ▴" in alpha_d1.snapshot().row(1):
            alpha_d1.key("Esc", settle_ms=150)

        # Multi-display on Node alpha: second display claims its own Desktop 2.
        alpha_d2 = cluster.start_display("alpha-d2", "alpha", cols=cols, rows=rows)
        if "BEE ▴" in alpha_d2.snapshot().row(1):
            alpha_d2.key("Esc", settle_ms=150)
        d1_bar = alpha_d1.snapshot().row(1)
        d2_bar = alpha_d2.snapshot().row(1)
        checks["multi_display_distinct_desktops"] = ("Desktop 1" in d1_bar) and ("Desktop 2" in d2_bar)
        record(alpha_d1, "01-alpha-display1", "alpha Display 1 (Desktop 1)")
        record(alpha_d2, "02-alpha-display2", "alpha Display 2 (Desktop 2)")

        # Second node (beta) joins the shared hive automatically.
        beta_d1 = cluster.start_display("beta-d1", "beta", cols=cols, rows=rows)
        if "BEE ▴" in beta_d1.snapshot().row(1):
            beta_d1.key("Esc", settle_ms=150)
        # Create a spare desktop on beta so alpha Display 2 can move onto it.
        beta_d1.key("F3", settle_ms=200)
        beta_d1.wait_for("Bees", timeout=8.0)
        beta_d1.key("n", settle_ms=250)
        beta_d1.wait_idle(quiet_ms=300)
        beta_d1.key("Esc", settle_ms=150)
        record(beta_d1, "03-beta-display1", "beta Display 1")

        # Cross-node Bees menu (F3) on alpha Display 1: verify both nodes + other display.
        alpha_d1.key("F3", settle_ms=200)
        alpha_d1.wait_for("Bees", timeout=8.0)
        alpha_d1.wait_for("beta", timeout=15.0)
        snap_f3_alpha = record(alpha_d1, "04-f3-alpha-multi-node", "F3 Bees on alpha (2 nodes + 2 displays)")
        checks["f3_shows_other_display"] = "other display" in snap_f3_alpha.text()
        checks["nodes_discovered"] = ("alpha" in snap_f3_alpha.text()) and ("beta" in snap_f3_alpha.text())

        # Click beta tab directly via mouse to verify tab_at hitbox alignment.
        alpha_d1.click("beta", region=(1, 3, cols, 1))
        alpha_d1.wait_for("Desktop", timeout=10.0)
        alpha_d1.wait_idle(quiet_ms=350)
        snap_f3_beta = record(alpha_d1, "05-f3-browsing-beta", "F3 browsing peer node beta")
        checks["cross_node_tab_click"] = "Browsing" in snap_f3_beta.text() or "Enter show here" in snap_f3_beta.text()
        alpha_d1.key("Esc", settle_ms=150)

        # Multi-workspace: add folder gamma on alpha Display 2 and switch Desktop 2 to work in gamma.
        alpha_d2.key("F3", settle_ms=200)
        alpha_d2.wait_for("Bees", timeout=8.0)
        alpha_d2.key("a", settle_ms=200)
        alpha_d2.wait_idle(quiet_ms=200)
        alpha_d2.type_text(str(extra_ws), delay_ms=5)
        alpha_d2.key("Enter", settle_ms=250)
        alpha_d2.wait_for("gamma", timeout=8.0)
        alpha_d2.click("gamma")
        alpha_d2.key("Enter", settle_ms=250)
        alpha_d2.wait_for("gamma", timeout=8.0)
        alpha_d2.wait_idle(quiet_ms=300)
        snap_ws = record(alpha_d2, "06-alpha-d2-workspace-gamma", "alpha Display 2 switched to workspace gamma")
        checks["multi_workspace_switch"] = "gamma" in snap_ws.row(1)

        # Processes -> Hive on alpha Display 1 showing live 2-node cluster telemetry.
        alpha_d1.key("F1", settle_ms=180)
        alpha_d1.wait_for("Processes", timeout=5.0)
        alpha_d1.click("Processes")
        alpha_d1.wait_for("PROCESSES", timeout=10.0)
        alpha_d1.click("Hive")
        alpha_d1.wait_for("2 of 2 nodes", timeout=15.0)
        alpha_d1.wait_idle(quiet_ms=400)
        snap_hive = record(alpha_d1, "07-processes-hive-2nodes", "Processes -> Hive (2 of 2 nodes)")
        checks["hive_telemetry_2_nodes"] = "2 of 2 nodes" in snap_hive.text() and "2 nodes" in snap_hive.text()

        quit_results = cluster.quit_all(timeout=10.0)

    sheet = out_dir / "sheet-cluster.png"
    if snaps:
        render_comparison_sheet(snaps[:6], sheet, columns=2, annotate=True)
    payload = {
        "nodes_discovered": checks.get("nodes_discovered", False),
        "checks": checks,
        "quit_results": {k: {"seconds": v[0], "exit_code": v[1]} for k, v in quit_results.items()},
        "sheet": str(sheet),
        "reports": [rep.to_dict() for rep in reports],
    }
    (out_dir / "cluster_audit.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return payload


def _parse_sizes(spec: str) -> List[Tuple[int, int]]:
    result: List[Tuple[int, int]] = []
    for item in spec.split(","):
        item = item.strip()
        if not item:
            continue
        w_str, h_str = item.lower().split("x", 1)
        result.append((int(w_str), int(h_str)))
    return result


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m tools.tui", description="Bee interactive TUI test harness")
    sub = parser.add_subparsers(dest="command", required=True)

    p_tour = sub.add_parser("tour", help="Run a multi-size visual UX tour of core Bee screens")
    p_tour.add_argument("--binary", default=shutil.which("bee"), help="Path to bee executable")
    p_tour.add_argument("--cwd", default=None, help="Existing workspace directory (default: fresh isolated temp dir)")
    p_tour.add_argument("--out", required=True, help="Output directory for PNGs, sheets, and audit reports")
    p_tour.add_argument("--sizes", default="60x18,80x24,120x36,160x48", help="Comma-separated WxH sizes")

    p_run = sub.add_parser("run", help="Execute a declarative JSON/YAML TUI scenario")
    p_run.add_argument("scenario", help="Path to scenario .json or .yaml file")
    p_run.add_argument("--binary", default=shutil.which("bee"), help="Path to bee executable")
    p_run.add_argument("--cwd", default=None, help="Existing workspace directory (default: fresh isolated temp dir)")
    p_run.add_argument("--out", required=True, help="Output directory for captures and summary")
    p_run.add_argument("--cols", type=int, default=120)
    p_run.add_argument("--rows", type=int, default=36)

    p_cluster = sub.add_parser("cluster", help="Run a live multi-node, multi-display, multi-workspace cluster tour")
    p_cluster.add_argument("--binary", default=shutil.which("bee"), help="Path to bee executable")
    p_cluster.add_argument("--out", required=True, help="Output directory for cluster captures and audit report")
    p_cluster.add_argument("--cols", type=int, default=120)
    p_cluster.add_argument("--rows", type=int, default=36)

    args = parser.parse_args(argv)
    if args.command == "cluster":
        result = run_cluster_tour(
            binary=args.binary,
            out_dir=Path(args.out),
            cols=args.cols,
            rows=args.rows,
        )
        print(
            f"Cluster tour complete: {len(result['reports'])} captures, "
            f"nodes_discovered={result['nodes_discovered']}, out={args.out}"
        )
        return 0
    if args.command == "tour":
        result = run_tour(
            binary=args.binary,
            cwd=args.cwd,
            out_dir=Path(args.out),
            sizes=_parse_sizes(args.sizes),
            isolated_workspace=args.cwd is None,
        )
        print(
            f"Tour complete: {len(result['reports'])} captures, "
            f"quit={result['quit_seconds']}s, exit={result['exit_code']}, out={args.out}"
        )
        return 0

    raw_text = Path(args.scenario).read_text(encoding="utf-8")
    doc = yaml.safe_load(raw_text)
    steps = doc["steps"] if isinstance(doc, dict) and "steps" in doc else doc
    result = run_scenario(
        steps,
        binary=args.binary,
        cwd=args.cwd,
        out_dir=Path(args.out),
        cols=args.cols,
        rows=args.rows,
        isolated_workspace=args.cwd is None,
    )
    print(f"Scenario complete: {result['steps']} steps, out={args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
