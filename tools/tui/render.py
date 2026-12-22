"""Crisp truecolor PNG screenshot and multi-size comparison renderer for Bee TUI snapshots."""
from __future__ import annotations

from pathlib import Path
from typing import Dict, Optional, Sequence, Tuple, Union

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    Image = None  # type: ignore[assignment]
    ImageDraw = None  # type: ignore[assignment]
    ImageFont = None  # type: ignore[assignment]

from .inspect import CompositionReport, analyze_screen
from .session import Cell, ScreenSnapshot

_DEFAULT_BG = (15, 18, 24)
_DEFAULT_FG = (224, 228, 236)

_NAMED_COLORS: Dict[str, Tuple[int, int, int]] = {
    "black": (24, 28, 36),
    "red": (224, 108, 117),
    "green": (152, 195, 121),
    "brown": (229, 192, 123),
    "yellow": (229, 192, 123),
    "blue": (97, 175, 239),
    "magenta": (198, 120, 221),
    "cyan": (86, 182, 194),
    "white": (218, 222, 230),
    "brightblack": (92, 99, 112),
    "brightred": (240, 128, 138),
    "brightgreen": (175, 218, 146),
    "brightbrown": (245, 210, 145),
    "brightyellow": (245, 210, 145),
    "brightblue": (128, 195, 250),
    "brightmagenta": (214, 148, 235),
    "brightcyan": (114, 206, 218),
    "brightwhite": (248, 250, 252),
}

_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/noto/NotoSansMono-Regular.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
)
_BOLD_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/truetype/noto/NotoSansMono-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
)


def _resolve_color(value: str, default: Tuple[int, int, int]) -> Tuple[int, int, int]:
    if not value or value == "default":
        return default
    low = value.lower()
    if low in _NAMED_COLORS:
        return _NAMED_COLORS[low]
    if len(low) == 6:
        try:
            return (int(low[0:2], 16), int(low[2:4], 16), int(low[4:6], 16))
        except ValueError:
            pass
    return default


def _load_fonts(font_size: int) -> Tuple[ImageFont.ImageFont, ImageFont.ImageFont]:
    regular = None
    bold = None
    for path in _FONT_CANDIDATES:
        if Path(path).is_file():
            regular = ImageFont.truetype(path, font_size)
            break
    for path in _BOLD_FONT_CANDIDATES:
        if Path(path).is_file():
            bold = ImageFont.truetype(path, font_size)
            break
    if regular is None:
        regular = ImageFont.load_default()
    if bold is None:
        bold = regular
    return regular, bold


_BOX_LINES = {
    "─": ("l", "r"),
    "━": ("l", "r"),
    "│": ("u", "d"),
    "┃": ("u", "d"),
    "┌": ("r", "d"),
    "╭": ("r", "d"),
    "┐": ("l", "d"),
    "╮": ("l", "d"),
    "└": ("r", "u"),
    "╰": ("r", "u"),
    "┘": ("l", "u"),
    "╯": ("l", "u"),
    "├": ("u", "d", "r"),
    "┤": ("u", "d", "l"),
    "┬": ("l", "r", "d"),
    "┴": ("l", "r", "u"),
    "┼": ("l", "r", "u", "d"),
}


def _draw_box_glyph(
    draw: ImageDraw.ImageDraw,
    char: str,
    x0: int,
    y0: int,
    cw: int,
    ch: int,
    color: Tuple[int, int, int],
) -> bool:
    dirs = _BOX_LINES.get(char)
    if not dirs:
        return False
    cx = x0 + cw // 2
    cy = y0 + ch // 2
    width = 2 if char in ("━", "┃") else 1
    if "l" in dirs:
        draw.line([(x0, cy), (cx, cy)], fill=color, width=width)
    if "r" in dirs:
        draw.line([(cx, cy), (x0 + cw, cy)], fill=color, width=width)
    if "u" in dirs:
        draw.line([(cx, y0), (cx, cy)], fill=color, width=width)
    if "d" in dirs:
        draw.line([(cx, cy), (cx, y0 + ch)], fill=color, width=width)
    return True


def render_png(
    snapshot: ScreenSnapshot,
    output_path: Optional[Union[str, Path]] = None,
    *,
    font_size: int = 15,
    padding: int = 12,
    header: bool = True,
    annotate: bool = False,
    report: Optional[CompositionReport] = None,
) -> Image.Image:
    """Render a ScreenSnapshot into a truecolor PNG with optional layout annotations."""
    if Image is None or ImageDraw is None or ImageFont is None:
        raise RuntimeError("Pillow is required for PNG screenshot rendering (pip install Pillow)")
    regular, bold = _load_fonts(font_size)
    bbox = regular.getbbox("M")
    cw = max(8, int(round(regular.getlength("M"))) if hasattr(regular, "getlength") else (bbox[2] - bbox[0]))
    ch = max(14, int(round(font_size * 1.38)))

    analysis = report if report is not None else analyze_screen(snapshot)
    banner_h = (ch + 10) if header else 0
    img_w = snapshot.cols * cw + padding * 2
    img_h = snapshot.rows * ch + padding * 2 + banner_h
    image = Image.new("RGB", (img_w, img_h), _DEFAULT_BG)
    draw = ImageDraw.Draw(image)

    if header:
        draw.rectangle([(0, 0), (img_w, banner_h)], fill=(24, 29, 39))
        label = snapshot.name or "snapshot"
        title = (
            f"{label}  ·  {snapshot.cols}x{snapshot.rows} ({analysis.size_class})  ·  "
            f"windows:{len(analysis.windows)}  trunc:{len(analysis.truncations)}  issues:{len(analysis.issues)}"
        )
        draw.text((padding, 5), title, fill=(196, 206, 224), font=bold)
        draw.line([(0, banner_h - 1), (img_w, banner_h - 1)], fill=(54, 64, 82), width=1)

    ox = padding
    oy = padding + banner_h

    for y_idx, row_cells in enumerate(snapshot.cells):
        y0 = oy + y_idx * ch
        for x_idx, cell in enumerate(row_cells):
            x0 = ox + x_idx * cw
            fg = _resolve_color(cell.fg, _DEFAULT_FG)
            bg = _resolve_color(cell.bg, _DEFAULT_BG)
            if cell.reverse:
                fg, bg = bg, fg
            if bg != _DEFAULT_BG:
                draw.rectangle([(x0, y0), (x0 + cw, y0 + ch)], fill=bg)
            glyph = cell.char
            if glyph and glyph != " ":
                if not _draw_box_glyph(draw, glyph, x0, y0, cw, ch, fg):
                    draw.text((x0, y0 + 1), glyph, fill=fg, font=bold if cell.bold else regular)
            if cell.underscore:
                draw.line([(x0, y0 + ch - 2), (x0 + cw, y0 + ch - 2)], fill=fg, width=1)

    if snapshot.cursor_visible and 1 <= snapshot.cursor_x <= snapshot.cols and 1 <= snapshot.cursor_y <= snapshot.rows:
        cx0 = ox + (snapshot.cursor_x - 1) * cw
        cy0 = oy + (snapshot.cursor_y - 1) * ch
        draw.rectangle([(cx0, cy0), (cx0 + cw - 1, cy0 + ch - 1)], outline=(120, 210, 255), width=2)

    if annotate:
        overlay = image.convert("RGBA")
        ov = ImageDraw.Draw(overlay)
        for idx, win in enumerate(analysis.windows):
            x0 = ox + (win.x - 1) * cw
            y0 = oy + (win.y - 1) * ch
            x1 = x0 + win.width * cw
            y1 = y0 + win.height * ch
            color = (80, 200, 255, 220) if win.active else (160, 175, 200, 180)
            ov.rectangle([(x0, y0), (x1, y1)], outline=color, width=2)
            badge = f"W{idx + 1} {win.width}x{win.height} ({win.interior_width}x{win.interior_height})"
            badge_text_w = int(round(regular.getlength(badge))) if hasattr(regular, "getlength") else len(badge) * cw
            bw = badge_text_w + 10
            bx0 = max(ox, min(x1 - bw, img_w - padding - bw))
            by0 = min(y1 - ch, y0 + 2) if y0 <= oy + ch else (y0 - ch)
            ov.rectangle([(bx0, by0), (bx0 + bw, by0 + ch)], fill=(20, 44, 68, 220))
            ov.text((bx0 + 4, by0 + 1), badge, fill=(140, 225, 255, 255), font=regular)
        for y, x, _ in analysis.truncations:
            tx0 = ox + (x - 1) * cw
            ty0 = oy + (y - 1) * ch
            ov.rectangle([(tx0 - 1, ty0), (tx0 + cw + 1, ty0 + ch)], outline=(245, 185, 66, 230), width=2)
        for issue in analysis.issues:
            if issue.x and issue.y and issue.width and issue.height:
                ix0 = ox + (issue.x - 1) * cw
                iy0 = oy + (issue.y - 1) * ch
                ix1 = ix0 + issue.width * cw
                iy1 = iy0 + issue.height * ch
                col = (255, 92, 92, 220) if issue.severity == "warning" else (245, 195, 70, 200)
                ov.rectangle([(ix0, iy0), (ix1, iy1)], outline=col, width=2)
        image = overlay.convert("RGB")

    if output_path is not None:
        out = Path(output_path)
        out.parent.mkdir(parents=True, exist_ok=True)
        image.save(out)
    return image


def render_comparison_sheet(
    snapshots: Sequence[ScreenSnapshot],
    output_path: Union[str, Path],
    *,
    columns: int = 2,
    annotate: bool = True,
    font_size: int = 12,
    gap: int = 16,
) -> Image.Image:
    """Stitch multiple screenshots (for example across size classes) into one comparison PNG."""
    if not snapshots:
        raise ValueError("snapshots must be non-empty")
    tiles = [render_png(snap, font_size=font_size, annotate=annotate) for snap in snapshots]
    cols = max(1, min(columns, len(tiles)))
    rows = (len(tiles) + cols - 1) // cols
    col_widths = [0] * cols
    row_heights = [0] * rows
    for idx, tile in enumerate(tiles):
        r, c = divmod(idx, cols)
        col_widths[c] = max(col_widths[c], tile.width)
        row_heights[r] = max(row_heights[r], tile.height)
    sheet_w = sum(col_widths) + gap * (cols + 1)
    sheet_h = sum(row_heights) + gap * (rows + 1)
    sheet = Image.new("RGB", (sheet_w, sheet_h), (10, 12, 16))
    y = gap
    for r in range(rows):
        x = gap
        for c in range(cols):
            idx = r * cols + c
            if idx < len(tiles):
                sheet.paste(tiles[idx], (x, y))
            x += col_widths[c] + gap
        y += row_heights[r] + gap
    out = Path(output_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out)
    return sheet


def snapshot_from_ansi(
    rows: Sequence[str],
    *,
    cols: int,
    name: str = "ansi",
) -> ScreenSnapshot:
    """Convert ANSI-escaped terminal rows into a ScreenSnapshot via pyte."""
    try:
        import pyte as _pyte
    except ImportError as exc:
        raise RuntimeError("pyte is required for snapshot_from_ansi (pip install pyte)") from exc
    height = max(1, len(rows))
    width = max(1, cols)
    screen = _pyte.Screen(width, height)
    stream = _pyte.ByteStream(screen)
    payload = "\r\n".join(rows).encode("utf-8")
    stream.feed(payload)
    cells_rows = []
    for y in range(height):
        buf = screen.buffer[y]
        cells_rows.append(
            tuple(
                Cell(
                    char=buf[x].data or " ",
                    fg=str(buf[x].fg),
                    bg=str(buf[x].bg),
                    bold=bool(buf[x].bold),
                    italics=bool(buf[x].italics),
                    underscore=bool(buf[x].underscore),
                    reverse=bool(buf[x].reverse),
                )
                for x in range(width)
            )
        )
    return ScreenSnapshot(
        cols=width,
        rows=height,
        timestamp=0.0,
        lines=tuple(screen.display),
        cells=tuple(cells_rows),
        cursor_x=1,
        cursor_y=1,
        cursor_visible=False,
        name=name,
    )


def render_ansi_rows(
    rows: Sequence[str],
    output_path: Union[str, Path],
    *,
    cols: int,
    name: str = "ansi",
    annotate: bool = False,
) -> Image.Image:
    """Render ANSI-escaped rows directly to a PNG screenshot."""
    snap = snapshot_from_ansi(rows, cols=cols, name=name)
    return render_png(snap, output_path, annotate=annotate)
