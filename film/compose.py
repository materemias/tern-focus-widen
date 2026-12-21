# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow"]
# ///
"""Turns a take (film/take.py) into docs/focus-widen.mp4 and docs/focus-widen.gif: each frame is
the Tern window on a cream page under the caption of the moment, with the pointer drawn in, since
window shots carry none, and a ring where it clicks.

    uv run film/compose.py [WORK]   (default /tmp/focus-widen-film)
"""

import json
import shutil
import subprocess
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

WORK = Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/focus-widen-film")
DOCS = Path(__file__).resolve().parent.parent / "docs"
NAME = "focus-widen"
FPS = 30
PAGE = (1200, 720)
CREAM = (244, 239, 227)
INK = (43, 42, 39)
ACCENT = (64, 156, 255)
CAPTION_BAND = 70
FADE_MS = 220
CLICK_MS = 380
# A classic arrow pointer, tip at (0, 0), in page pixels.
ARROW = [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)]


def font_file(pattern: str) -> str:
    return subprocess.run(["fc-match", "-f", "%{file}", pattern], capture_output=True, text=True, check=True).stdout


def latest(items: list[dict], t: float, kind: str | None = None) -> dict | None:
    found = None
    for item in items:
        if item["t"] > t:
            break
        if kind is None or item["kind"] == kind:
            found = item
    return found


timeline = json.loads((WORK / "timeline.json").read_text())
frames, events = timeline["frames"], timeline["events"]
window = timeline["size"]
scale = min((PAGE[0] - 80) / window[0], (PAGE[1] - CAPTION_BAND - 20) / window[1])
shown = (round(window[0] * scale), round(window[1] * scale))
origin = ((PAGE[0] - shown[0]) // 2, CAPTION_BAND)
caption_font = ImageFont.truetype(font_file("Noto Sans:bold"), 24)

mask = Image.new("L", shown, 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, shown[0] - 1, shown[1] - 1), radius=10, fill=255)
page = Image.new("RGB", PAGE, CREAM)
shadow = Image.new("L", PAGE, 0)
ImageDraw.Draw(shadow).rounded_rectangle(
    (origin[0], origin[1] + 6, origin[0] + shown[0], origin[1] + shown[1] + 6), radius=12, fill=90)
page.paste((0, 0, 0), (0, 0), shadow.filter(ImageFilter.GaussianBlur(9)))


def camera(t: float) -> list[float]:
    """The part of the window in view at `t`: the whole window until a camera event, then an eased
    move from the previous framing to the event's `rect` over its `ms`."""
    full = [0.0, 0.0, float(window[0]), float(window[1])]
    before, now = full, None
    for e in events:
        if e["kind"] != "camera":
            continue
        if e["t"] > t:
            break
        if now:
            before = now["rect"]
        now = e
    if not now:
        return full
    k = min(1.0, (t - now["t"]) / now["ms"])
    k = 2 * k * k if k < 0.5 else 1 - (-2 * k + 2) ** 2 / 2
    return [a + (b - a) * k for a, b in zip(before, now["rect"])]


def to_page(view: list[float], x: float, y: float) -> tuple[float, float]:
    return origin[0] + (x - view[0]) * shown[0] / view[2], origin[1] + (y - view[1]) * shown[1] / view[3]


out = WORK / "composed"
shutil.rmtree(out, ignore_errors=True)
out.mkdir()
count = int(timeline["end"] / 1000 * FPS)
loaded: dict[str, Image.Image] = {}
for n in range(count):
    t = n * 1000 / FPS
    file = latest(frames, t)["file"]
    if file not in loaded:
        loaded.clear()
        loaded[file] = Image.open(file).convert("RGB")
    view = camera(t)
    crop = (view[0], view[1], view[0] + view[2], view[1] + view[3])
    image = page.copy()
    image.paste(loaded[file].resize(shown, Image.LANCZOS, box=crop), origin, mask)
    draw = ImageDraw.Draw(image, "RGBA")

    caption = latest(events, t, "caption")
    if caption:
        alpha = round(255 * min(1, (t - caption["t"]) / FADE_MS))
        draw.text((PAGE[0] / 2, CAPTION_BAND / 2 + 1), caption["text"], font=caption_font, fill=(*INK, alpha), anchor="mm")

    move = latest(events, t, "move")
    if move:
        px, py = to_page(view, move["x"], move["y"])
        click = latest(events, t, "click")
        if click and t - click["t"] < CLICK_MS:
            k = (t - click["t"]) / CLICK_MS
            r = 5 + 13 * k
            draw.ellipse((px - r, py - r, px + r, py + r), outline=(*ACCENT, round(230 * (1 - k))), width=3)
        draw.polygon([(px + x, py + y) for x, y in ARROW], fill=(255, 255, 255, 255), outline=(20, 20, 20, 255))
    image.save(out / f"{n:05d}.png")

DOCS.mkdir(exist_ok=True)
frames_in = ["-framerate", str(FPS), "-i", str(out / "%05d.png")]
ffmpeg = ["ffmpeg", "-loglevel", "error", "-y"]
subprocess.run(
    [*ffmpeg, *frames_in, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "20", "-movflags", "+faststart",
     str(DOCS / f"{NAME}.mp4")],
    check=True,
)
subprocess.run(
    [*ffmpeg, *frames_in, "-filter_complex",
     "[0]fps=20,scale=960:-2:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];"
     "[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle",
     str(DOCS / f"{NAME}.gif")],
    check=True,
)
print(f"{count} frames, {count / FPS:.1f} s -> {DOCS / f'{NAME}.gif'}, {DOCS / f'{NAME}.mp4'}")
