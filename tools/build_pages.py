# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "opencv-python-headless", "pillow"]
# ///
"""Build coloring pages from LineArt/sources into the app bundle.

Each source dir LineArt/sources/NN-category/NN-slug/ holds one flat-color illustration
(black outlines, plain background). For each:

  Coloring/Resources/Pages/NN-category/NN-slug/lineart.png   black lines + alpha, CANVAS²
  Coloring/Resources/Pages/NN-category/NN-slug/regions.png   8-bit gray, pixel = region ID (1..254)
  Coloring/Resources/Pages/NN-category/NN-slug/sample.json   the example color of region 1, 2, …
  Coloring/Resources/Pages/NN-category/NN-slug/thumb.png     THUMB², lines on white
  Coloring/Resources/Pages/NN-category/NN-slug/sample.png    SAMPLE², the example coloring
  LineArt/debug/NN-slug.png                                  source | lines | example, for review

Lines are drawn where two colors of the illustration meet, so every region is closed
whether or not the illustration's own outline is.

NN-slug is the page's ID in the app (its saved artwork is filed under it), so it must be
unique across categories, and moving a page to another category keeps its artwork.

Usage: uv run tools/build_pages.py [--only NN-slug ...] [--self-check]
"""

from __future__ import annotations

import argparse
import heapq
import json
import shutil
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "LineArt" / "sources"
DEBUG = ROOT / "LineArt" / "debug"
OUT = ROOT / "Coloring" / "Resources" / "Pages"

CANVAS = 2048
WORK = CANVAS // 2  # colors are told apart at half size, lines drawn at full
MARGIN = 0.04
THUMB = 512
SAMPLE = 192
# Line widths in canvas pixels. The canvas shows at ~1440 px on an iPad mini 4, so the
# 16 px between two regions is ~5.5 pt; strokes inside a region (a smile, a knee) are finer.
SEAM = 16.0
DETAIL = 11.0
FINE = 8.0  # around an eye
# Enclosed areas below NOISE are no target for a finger; below SMALL they are a hard one.
SPECK_AREA = 350
NOISE_AREA = 1000
SMALL_AREA = 3000
MAX_REGIONS = 254  # 8-bit IDs, 0 reserved
WARN_REGIONS = 40


@dataclass
class Page:
    source: np.ndarray  # BGR, CANVAS²
    ink: np.ndarray     # 0…1
    regions: np.ndarray  # uint8 IDs, 1 = background
    colors: np.ndarray  # BGR of region 1, 2, …
    small: int
    problems: list[str]

    def filled(self) -> np.ndarray:
        paint = np.vstack([[0, 0, 0], self.colors])[self.regions]
        return (paint * (1 - self.ink[..., None])).astype(np.uint8)

    def lines(self) -> np.ndarray:
        return ((1 - self.ink) * 255).round().astype(np.uint8)


def disk(radius: int) -> np.ndarray:
    return cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * radius + 1, 2 * radius + 1))


def depth(mask: np.ndarray) -> np.ndarray:
    """Distance from each pixel of the mask to its edge."""
    return cv2.distanceTransform(mask.astype(np.uint8), cv2.DIST_L2, 5)


def away(mask: np.ndarray) -> np.ndarray:
    """Distance from each pixel outside the mask to it."""
    return depth(~mask)


def grow(mask: np.ndarray, radius: int) -> np.ndarray:
    return cv2.dilate(mask.astype(np.uint8), disk(radius)) > 0


def components(mask: np.ndarray, connectivity: int = 4) -> tuple[int, np.ndarray, np.ndarray]:
    n, labels, stats, _ = cv2.connectedComponentsWithStats(mask.astype(np.uint8), connectivity=connectivity)
    return n, labels, stats[:, 4]


def spread(values: np.ndarray, known: np.ndarray) -> np.ndarray:
    """Every pixel takes the value of the nearest known one."""
    _, index = cv2.distanceTransformWithLabels((~known).astype(np.uint8), cv2.DIST_L2, 5,
                                               labelType=cv2.DIST_LABEL_PIXEL)
    table = np.zeros((index.max() + 1, *values.shape[2:]), values.dtype)
    table[index[known]] = values[known]
    return table[index]


def renumber(labels: np.ndarray) -> np.ndarray:
    return np.unique(labels, return_inverse=True)[1].reshape(labels.shape)


def to_lab(bgr: np.ndarray) -> np.ndarray:
    return cv2.cvtColor(bgr.astype(np.float32) / 255, cv2.COLOR_BGR2LAB)


def load(path: Path) -> tuple[np.ndarray, list[str]]:
    """The illustration on a CANVAS² page of its own background color, enlarged until its
    subject fills the page inside the margin, and what is wrong with its framing."""
    art = cv2.imread(str(path))
    if art is None:
        raise ValueError(f"{path.name}: not an image")
    size = max(art.shape[:2])
    paper = np.median(np.concatenate([art[:8].reshape(-1, 3), art[-8:].reshape(-1, 3),
                                      art[:, :8].reshape(-1, 3), art[:, -8:].reshape(-1, 3)]), axis=0)
    off = cv2.GaussianBlur(np.abs(art - paper).max(axis=2).astype(np.float32), (5, 5), 0) > 22
    count, labels, sizes = components(off)
    subject = np.isin(labels, [i for i in range(1, count) if sizes[i] > size ** 2 * 0.0004])
    if not subject.any():
        raise ValueError(f"{path.name}: nothing but background")
    ys, xs = np.nonzero(subject)
    box = max(np.ptp(xs), np.ptp(ys)) + 1
    problems = []
    if np.concatenate([subject[2], subject[-3], subject[:, 2], subject[:, -3]]).mean() > 0.004:
        problems.append("touches the edge")
    if box < size * 0.45:
        problems.append("drawn small")
    scale = CANVAS * (1 - 2 * MARGIN) / box
    center = np.array([xs.min() + xs.max() + 1, ys.min() + ys.max() + 1]) / 2
    shift = CANVAS / 2 - center * scale
    page = cv2.warpAffine(art, np.array([[scale, 0, shift[0]], [0, scale, shift[1]]]), (CANVAS, CANVAS),
                          flags=cv2.INTER_CUBIC, borderMode=cv2.BORDER_CONSTANT, borderValue=paper.tolist())
    return page, problems


def apart(p: np.ndarray, q: np.ndarray) -> float:
    """How different two paints are. A shadow keeps the hue and loses lightness, and some
    chroma with it, so those count less: a shaded side belongs to the lit one."""
    d = p - q
    cp, cq = np.hypot(p[1], p[2]), np.hypot(q[1], q[2])
    hue = np.sqrt(max(0.0, d[1] ** 2 + d[2] ** 2 - (cp - cq) ** 2))
    if min(cp, cq) > 8:  # between muted paints, green and tan are close in distance only
        turn = abs((np.arctan2(p[2], p[1]) - np.arctan2(q[2], q[1]) + np.pi) % (2 * np.pi) - np.pi)
        hue = max(hue, 0.6 * np.degrees(turn))
    if min(cp, cq) < 5:  # no shadow takes a color all the way to grey
        hue = max(hue, 0.8 * abs(cp - cq))
    # Cel shading takes ~12–20 off the lightness; what is darker than that is another paint.
    light = 0.25 * abs(d[0]) + max(0.0, abs(d[0]) - 20)
    return float(np.sqrt(hue ** 2 + (0.6 * (cp - cq)) ** 2 + light ** 2))


def merge_shades(areas: np.ndarray, paint: np.ndarray) -> np.ndarray:
    """Join touching areas that are one paint in light and shadow, or too small to matter,
    closest pair first. Areas an outline separates don't touch: 0 is the ink between them."""
    n, flat = int(areas.max()) + 1, areas.ravel()
    size = np.bincount(flat, minlength=n).astype(float)
    total = np.stack([np.bincount(flat, paint[..., c].ravel(), minlength=n) for c in range(3)], -1)
    keys = []
    for a, b in ((areas[:, :-1], areas[:, 1:]), (areas[:-1], areas[1:])):
        touch = (a != b) & (a > 0) & (b > 0)
        keys.append(np.minimum(a[touch], b[touch]) * n + np.maximum(a[touch], b[touch]))
    border: list[dict[int, int]] = [{} for _ in range(n)]
    for pair, length in zip(*(v.tolist() for v in np.unique(np.concatenate(keys), return_counts=True))):
        a, b = divmod(pair, n)
        border[a][b] = border[b][a] = length

    queue: list[tuple[float, int, int, float, float]] = []

    def consider(a: int, b: int) -> None:
        difference, length = apart(total[a] / size[a], total[b] / size[b]), border[a][b]
        if min(size[a], size[b]) < 450:
            heapq.heappush(queue, (difference - 0.05 * length - 1000, a, b, size[a], size[b]))
        elif difference < 15 and length > 12:  # less is a pinhole in the outline
            heapq.heappush(queue, (difference, a, b, size[a], size[b]))

    for a in range(n):
        for b in border[a]:
            if a < b:
                consider(a, b)
    owner = np.arange(n)
    while queue:
        _, a, b, size_a, size_b = heapq.heappop(queue)
        if size[a] != size_a or size[b] != size_b:
            continue  # one of them has grown or gone since
        small, large = (a, b) if size[a] < size[b] else (b, a)
        owner[owner == small] = large
        size[large] += size[small]
        total[large] += total[small]
        size[small] = 0
        for c, length in border[small].items():
            del border[c][small]
            if c != large:
                border[large][c] = border[c][large] = border[large].get(c, 0) + length
        border[small] = {}
        for c in border[large]:
            consider(large, c)
    return owner[areas]


def dark_areas(areas: np.ndarray, lightness: np.ndarray) -> np.ndarray:
    """Which areas are about as dark as ink, by area. Their outline can't be told from them."""
    flat = areas.ravel()
    return np.bincount(flat, lightness.ravel()) / np.maximum(np.bincount(flat), 1) < 38


def cut_tendrils(areas: np.ndarray, ink: np.ndarray, dark: np.ndarray, radius: int) -> np.ndarray:
    """Give a region's thin runaway strips to its neighbors, unless ink frames them. A dark
    area's strips (spiky hair) are its shape."""
    out = areas + 1
    for i in np.flatnonzero(~dark):
        mask = (areas == i).astype(np.uint8)
        strips = (mask > 0) & (cv2.morphologyEx(mask, cv2.MORPH_OPEN, disk(radius)) == 0)
        n, labels, sizes = components(strips, 8)
        for j in range(1, n):
            strip = labels == j
            rim = grow(strip, 2) & (areas != i)
            if sizes[j] < 12 or not rim.any() or ink[rim].mean() < 0.55:
                out[strip] = 0
    return spread(out, out > 0) - 1


def stroke_width(mask: np.ndarray) -> float:
    """The median width along the strokes' center lines, hairlines and grain aside."""
    inside = depth(mask)
    ridge = (inside > 1.2) & (inside >= cv2.dilate(inside, np.ones((3, 3))) - 0.45)
    return float(np.median(2 * inside[ridge] - 1)) if ridge.any() else 0.0


def find_ink(lab: np.ndarray) -> np.ndarray:
    """How much each pixel is ink, 0…1: far darker than the paint around it, and no wider
    than the drawing's lines. A tyre is dark and wide, the shaded edge of a door only a
    little darker: both are paint."""
    lightness = lab[..., 0] + 1

    def darker(reach: int, limit: float = 0.76) -> np.ndarray:
        around = cv2.morphologyEx(lightness, cv2.MORPH_CLOSE, disk(reach))
        return np.clip((limit - lightness / around) / 0.16, 0, 1) * np.clip((around - lightness - 6) / 8, 0, 1)

    # Reach has to span a line where three meet, and no more: a wider dark part isn't ink.
    width = stroke_width(darker(14) > 0.5)
    reach = min(14, max(6, round(width * 0.9 + 1)))
    soft = darker(reach)
    # Where a line pales between two dark stretches it is still that line, not two dashes.
    pale = darker(reach, 0.9)
    _, labels, _ = components(pale > 0.5, 8)
    strong = np.bincount(labels.ravel(), (soft > 0.5).ravel()) / np.maximum(np.bincount(labels.ravel()), 1)
    strong[0] = 0
    soft = np.where((strong > 0.4)[labels], pale, soft)
    wide = cv2.morphologyEx((soft > 0.5).astype(np.uint8), cv2.MORPH_OPEN, disk(reach)) > 0
    soft[grow(wide, 1)] = 0
    return soft


def split_colors(lab: np.ndarray, ink: np.ndarray) -> np.ndarray:
    """The illustration's color areas, from 0, each reaching under the ink to its neighbor."""
    free = away(ink) > 1.5
    paint = spread(cv2.merge([cv2.medianBlur(c, 5) for c in cv2.split(lab)]), free)

    sampled = paint[free][::17]
    shades, count = np.unique(np.round(sampled / 5).astype(int), axis=0, return_counts=True)
    table: list[np.ndarray] = []
    for i in np.argsort(-count):
        if count[i] < len(sampled) * 0.0006:
            break
        if all(np.linalg.norm(shades[i] * 5.0 - t) > 11 for t in table):
            table.append(shades[i] * 5.0)
    nearest = np.argmin(((paint[:, :, None] - np.array(table, np.float32)) ** 2).sum(-1), -1)

    areas, total = np.zeros(nearest.shape, np.int64), 0
    for t in range(len(table)):
        n, labels, _ = components((nearest == t) & free)
        areas[labels > 0] = labels[labels > 0] + total
        total += n - 1
    areas = merge_shades(areas, paint)
    areas[(np.bincount(areas.ravel()) < 250)[areas]] = 0
    areas = renumber(spread(areas, areas > 0))
    areas = cut_tendrils(areas, grow(ink, 1), dark_areas(areas, paint[..., 0]), 7)

    whole, total = np.zeros(areas.shape, np.int64), 0
    for i in range(int(areas.max()) + 1):
        n, labels, sizes = components(areas == i)
        for j in range(1, n):
            if sizes[j] >= 420:
                total += 1
                whole[labels == j] = total
    return renumber(spread(whole, whole > 0))


def eye_whites(lab: np.ndarray) -> np.ndarray:
    """White patches around a pupil: far smaller than any part worth coloring, and the face
    is dead without them."""
    lightness = lab[..., 0]
    white = (lightness > 82) & (np.hypot(lab[..., 1], lab[..., 2]) < 18)
    _, dark, sizes = components(lightness < 30)
    thick = np.bincount(dark[depth(dark > 0) > 3.5], minlength=len(sizes)) > 0  # a mouth is a line
    pupils = (dark > 0) & ((sizes < 2500) & thick)[dark]
    n, labels, stats, _ = cv2.connectedComponentsWithStats(white.astype(np.uint8), connectivity=4)
    out = np.zeros(white.shape, np.int64)
    for i in np.flatnonzero((stats[:, 4] >= 60) & (stats[:, 4] < 3000)):
        x, y, w, h = stats[i, :4]
        box = (slice(max(0, y - 6), y + h + 6), slice(max(0, x - 6), x + w + 6))
        patch = labels[box] == i
        rim = grow(patch, 4) & ~patch
        if pupils[box][rim].mean() > 0.2:
            out[box][patch] = i
    return out


def smooth(areas: np.ndarray, sigma: float) -> np.ndarray:
    """Round off the areas' borders."""
    best, out = np.zeros(areas.shape, np.float32), areas.copy()
    pad = int(3 * sigma) + 2
    for i in range(int(areas.max()) + 1):
        mask = (areas == i).astype(np.uint8)
        x, y, w, h = cv2.boundingRect(mask)
        if not w:
            continue
        box = (slice(max(0, y - pad), y + h + pad), slice(max(0, x - pad), x + w + pad))
        weight = cv2.GaussianBlur(mask[box].astype(np.float32), (0, 0), sigma)
        wins = weight > best[box]
        best[box][wins] = weight[wins]
        out[box][wins] = i
    return out


def pen(mask: np.ndarray, width: float) -> np.ndarray:
    """A stroke of this width along the mask."""
    return np.clip(width / 2 - away(mask) + 0.5, 0, 1)


def widen(mask: np.ndarray, by: float) -> np.ndarray:
    return np.clip(by - away(mask) + depth(mask) + 0.5, 0, 1)


def draw_lines(small: np.ndarray) -> np.ndarray:
    """Coverage of the page's lines: the illustration's own ink, brought up to width, and
    a line along every border between two areas where it has none."""
    lab = to_lab(small)
    soft = find_ink(lab)
    ink = soft > 0.5
    areas = split_colors(lab, ink)
    eyes = eye_whites(lab)
    # A border the illustration only colored has no outline to follow and comes out ragged.
    bare = (away(ink) > 5) & ~grow(dark_areas(areas, lab[..., 0])[areas], 8)
    areas = smooth(np.where(bare, smooth(areas, 6), smooth(areas, 2)), 2)
    areas = renumber(np.where(eyes > 0, eyes + areas.max(), areas))
    areas = smooth(np.repeat(np.repeat(areas, 2, 0), 2, 1), 5)

    size = (CANVAS, CANVAS)
    drawn = cv2.GaussianBlur(cv2.resize(soft, size, interpolation=cv2.INTER_CUBIC), (0, 0), 1.2) > 0.35
    # Pupils, nostrils and buttons are too small to color: they stay ink.
    dark = cv2.resize(lab[..., 0], size, interpolation=cv2.INTER_CUBIC) < 30
    _, labels, boxes, _ = cv2.connectedComponentsWithStats(dark.astype(np.uint8), connectivity=4)
    sizes = boxes[:, 4]
    # A big round one is still an eye, not a tyre or a tail tip.
    round_ = (sizes > 0.68 * boxes[:, 2] * boxes[:, 3]) & (abs(boxes[:, 2] - boxes[:, 3]) < 0.4 * boxes[:, 2:4].max(1))
    solid = (sizes < np.where(round_, 16_000, 5000)) \
        & (np.bincount(labels[depth(dark) > DETAIL * 0.6], minlength=len(sizes)) > 0)
    lightness = cv2.resize(lab[..., 0], size)
    for i in np.flatnonzero(solid):  # the darkest patch of a dark brown ear is still ear
        x, y, w, h = boxes[i, :4]
        box = (slice(max(0, y - 9), y + h + 9), slice(max(0, x - 9), x + w + 9))
        mark = labels[box] == i
        rim = grow(mark, 8) & ~grow(mark, 3)
        solid[i] = lightness[box][rim].mean() - lightness[box][mark].mean() > 12
    solid = solid[labels] & dark
    _, labels, sizes = components(drawn | solid, 8)
    drawn, solid = drawn & (sizes >= 100)[labels], solid & (sizes >= 100)[labels]
    # The rim of a pupil is part of it, not a line to bring up to width.
    n, labels, _ = components(drawn & ~solid, 8)
    reach = np.zeros(n)
    np.maximum.at(reach, labels.ravel(), away(solid).ravel())
    rim = (reach < DETAIL)[labels] & (labels > 0)
    drawn, solid = drawn & ~rim, solid | rim
    # What is black all over needs no outline, only what lies around it.
    paint = np.bincount(areas.ravel(), solid.ravel()) < 0.6 * np.bincount(areas.ravel())
    areas = spread(areas, paint[areas])
    border = np.zeros(size, bool)
    border[:, :-1] |= areas[:, :-1] != areas[:, 1:]
    border[:-1] |= areas[:-1] != areas[1:]

    width = stroke_width(drawn)
    # Around an eye or a button the full width would leave nothing inside.
    fine = grow((np.bincount(areas.ravel()) < 5000)[areas], 3)
    outline = drawn & (away(border) < SEAM) & ~grow(fine, 6)
    lines = np.maximum(widen(outline, max(0.0, (SEAM - width) / 2)),
                       widen(drawn & ~solid, max(0.0, (DETAIL - width) / 2)))
    lines = np.maximum(lines, widen(solid, 0.5))
    # Under a hairline as well: ink that comes and goes would make the line thick and thin.
    for path, thickness in ((border & ~grow(fine | solid, 2), SEAM), (border & ~grow(drawn | solid, 2), FINE),
                            (border, 5.0)):
        lines = np.maximum(lines, pen(path, thickness))
    return cv2.GaussianBlur(lines, (0, 0), 0.8)


def close_gaps(ink: np.ndarray, gap: int = 48) -> np.ndarray:
    """Finish the lines that stop just short of another one: where a shape is pinched to
    less than the gap between two parts both worth coloring, and a line ends there, it goes
    on across. A wrist or the root of a tail is pinched too, but no line ends at it."""
    small = cv2.resize(ink, (WORK, WORK), interpolation=cv2.INTER_AREA)
    paper = small < 0.5
    room = depth(paper)
    _, shapes, _ = components(paper)
    inside = paper & (shapes != shapes[0, 0])
    reach = gap // 4

    def line_ends(at: np.ndarray, toward: np.ndarray) -> bool:
        """One stroke arrives here from behind and no other passes: it ends, pointing across."""
        ahead = np.arctan2(*(toward - at)[::-1])
        turn = np.radians(np.arange(-75, 76, 5))
        x, y = np.clip(at + 2 * SEAM * np.stack([-np.cos(ahead + turn), -np.sin(ahead + turn)], 1),
                       0, CANVAS - 1).astype(int).T
        inked = np.flatnonzero(ink[y, x] > 0.5)
        return 0 < len(inked) <= 10 and np.ptp(inked) == len(inked) - 1 and abs(np.degrees(turn[inked].mean())) < 50

    def flood(parts: np.ndarray) -> np.ndarray:
        # Downhill from the middle of each part, so two of them meet at the narrowest place.
        parts = parts.astype(np.float32)
        for level in range(reach - 1, -1, -1):
            open_ = inside & (room > level)
            while True:
                fresh = open_ & (parts == 0)
                reached = np.where(fresh, cv2.dilate(parts, np.ones((3, 3), np.uint8)), 0)
                if not reached.any():
                    break
                parts = parts + reached
        return parts.astype(np.int64)

    _, parts, _ = components(inside & (room > reach))
    big = np.bincount(flood(parts).ravel()) * 4 >= 3 * SMALL_AREA
    big[0] = False
    parts = flood(np.where(big[parts], parts, 0))
    border = np.zeros((WORK, WORK), np.uint8)
    for a, b, edge in ((parts[:, :-1], parts[:, 1:], border[:, :-1]), (parts[:-1], parts[1:], border[:-1])):
        edge |= (a != b) & (a > 0) & (b > 0)
    bridges = np.zeros((CANVAS, CANVAS), np.uint8)
    n, crossings = cv2.connectedComponents(border)
    for i in range(1, n):
        at = np.argwhere(crossings == i)[:, ::-1]
        # The border steps from pixel to pixel; a pen goes straight.
        start = at[np.linalg.norm(at - at[0], axis=1).argmax()]
        end = at[np.linalg.norm(at - start, axis=1).argmax()]
        start, end = start * 2 + 1, end * 2 + 1
        if line_ends(start, end) or line_ends(end, start):
            cv2.line(bridges, start, end, 1, 1)
    return np.maximum(ink, cv2.GaussianBlur(pen(bridges > 0, DETAIL), (0, 0), 0.8)) if bridges.any() else ink


def label_regions(ink: np.ndarray, source: np.ndarray) -> tuple[np.ndarray, np.ndarray, int]:
    """Region ID per pixel and each region's color in the illustration. Fills the specks
    that are neither a region nor a detail with ink.

    Line pixels take the ID of the nearest region, so a fill runs beneath the
    anti-aliased edge with no white halo, and a tap that lands on a line still fills
    something. The page background, what the corner shows, is region 1 on every page; the
    rest go largest first."""
    n, labels, sizes = components(ink < 0.5)
    background = int(labels[0, 0])
    order = [background] + [int(i) for i in np.argsort(-sizes) if i not in (0, background) and sizes[i] >= 60]
    color, lab = {}, {}
    for i in order:
        mask = labels == i
        core = mask & (depth(mask) > 4)
        color[i] = np.median(source[core if core.sum() > 150 else mask], axis=0)
        lab[i] = to_lab(color[i][None, None])[0, 0]
    unlike = lambda i, j: np.linalg.norm(lab[i] - lab[j])
    settled = {background}
    belongs = {}
    details: list[int] = []
    for i in order[1:]:
        if sizes[i] < 30_000 and unlike(i, background) < 4:
            belongs[i] = background  # the gap between two legs is background too
        elif sizes[i] < SMALL_AREA:
            around = [int(j) for j in np.unique(labels[grow(labels == i, 2 * int(SEAM))]) if int(j) in settled]
            alike = [j for j in around if unlike(i, j) < 14]
            if alike:
                belongs[i] = max(alike, key=lambda j: sizes[j])
            elif sizes[i] < NOISE_AREA:
                # The light in both eyes is one thing: small details of a color go together.
                # A speck's own color is half line, so it goes with the closest there is.
                closest = min([*around, *details], key=lambda j: unlike(i, j), default=0)
                if closest and unlike(i, closest) < (30 if sizes[i] < SPECK_AREA else 14):
                    belongs[i] = closest
                elif sizes[i] >= SPECK_AREA or lab[i][0] > 80:
                    details.append(i)
                else:
                    belongs[i] = 0
        if i not in belongs:
            settled.add(i)
    kept = [i for i in order if i not in belongs]
    if len(kept) > MAX_REGIONS:
        raise ValueError(f"{len(kept)} regions exceed {MAX_REGIONS}")
    table = np.zeros(n, np.uint8)
    for region, i in enumerate(kept, start=1):
        table[i] = region
    for i, owner in belongs.items():
        table[i] = table[owner] if owner else 0
    regions = table[labels]
    ink[grow((regions == 0) & (labels > 0), 3)] = 1  # its soft rim too, or it shows as a hairline
    regions = spread(regions, regions > 0)
    # A blot of ink alone on the background belongs to nothing.
    _, blots, area = components(ink > 0.05, 8)
    beside = np.unique(blots[regions != 1])
    stray = area < 2500
    stray[[0, *beside]] = False
    ink[stray[blots]] = 0
    colors = np.array([color[i] for i in kept], np.float32)
    # Paper is paper: an off-white part must not count as something to paint.
    tint = np.array([lab[i] for i in kept])
    colors[(tint[:, 0] > 94) & (np.hypot(tint[:, 1], tint[:, 2]) < 6)] = 255
    return regions, colors, sum(1 for i in kept if sizes[i] < SMALL_AREA and i not in details)


def make_page(path: Path) -> Page:
    source, problems = load(path)
    ink = draw_lines(cv2.resize(source, (WORK, WORK), interpolation=cv2.INTER_AREA))
    ink = close_gaps(ink)
    regions, colors, small = label_regions(ink, source)
    page = Page(source, ink, regions, colors, small, problems)
    page.problems += find_problems(page)
    return page


def find_problems(page: Page) -> list[str]:
    """Why a child couldn't color this page well (empty if fine). Thresholds: docs/FN.md."""
    problems = []
    count = len(page.colors)
    if not 3 <= count <= WARN_REGIONS:
        problems.append(f"{count} regions")
    if page.small > 6:
        problems.append(f"{page.small} small")
    if (depth(page.ink >= 0.5) > 25).sum() > 20_000:
        problems.append("solid black")
    # What the lines failed to keep apart: the background running into a white chest, say.
    half = (WORK, WORK)
    lost = np.linalg.norm(to_lab(cv2.resize(page.source, half, interpolation=cv2.INTER_AREA))
                          - to_lab(cv2.resize(np.vstack([[0, 0, 0], page.colors])[page.regions].astype(np.float32),
                                              half, interpolation=cv2.INTER_AREA)), axis=-1)
    clear = away(cv2.resize(page.ink, half, interpolation=cv2.INTER_AREA) > 0.1) > 3
    if ((lost > 30) & clear).mean() > 0.01:
        problems.append("colors lost")
    return problems


def sheet(page: Page, size: int) -> np.ndarray:
    """Source, lines and example side by side."""
    panels = (page.source, cv2.cvtColor(page.lines(), cv2.COLOR_GRAY2BGR), page.filled())
    return np.hstack([cv2.resize(p, (size, size), interpolation=cv2.INTER_AREA) for p in panels])


def save_page(page: Page, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    # Sixteen levels: a line is ink or paper plus an anti-aliased edge, which loses nothing
    # visible at ±8/255. The region map keeps 8 bits: its values are IDs, not tones.
    line = Image.fromarray(np.round(page.ink * 15).astype(np.uint8), "P")
    line.putpalette([0, 0, 0] * 16)
    line.save(out_dir / "lineart.png", optimize=True, bits=4, transparency=bytes(i * 17 for i in range(16)))
    Image.fromarray(page.regions, "L").save(out_dir / "regions.png", optimize=True)
    small = cv2.resize(page.lines(), (THUMB, THUMB), interpolation=cv2.INTER_AREA)
    # Not indexed: UIKit's preparingForDisplay() returns nil for an indexed PNG.
    thumb = (np.round(small / 17) * 17).astype(np.uint8)
    Image.fromarray(thumb, "L").save(out_dir / "thumb.png", optimize=True)
    example = cv2.resize(page.filled(), (SAMPLE, SAMPLE), interpolation=cv2.INTER_AREA)
    Image.fromarray(example[..., ::-1]).quantize(64).save(out_dir / "sample.png", optimize=True)
    hexes = [f"#{r:02X}{g:02X}{b:02X}" for b, g, r in page.colors.round().astype(int)]
    (out_dir / "sample.json").write_text(json.dumps(hexes) + "\n")


def build(src_dir: Path) -> tuple[bool, str]:
    cv2.setNumThreads(2)
    try:
        sources = [p for p in src_dir.iterdir() if p.suffix.lower() in (".png", ".webp")]
        if len(sources) != 1:
            raise ValueError(f"expected exactly one .png/.webp, found {len(sources)}")
        page = make_page(sources[0])
        save_page(page, OUT / src_dir.parent.name / src_dir.name)
        DEBUG.mkdir(parents=True, exist_ok=True)
        cv2.imwrite(str(DEBUG / f"{src_dir.name}.png"), sheet(page, 720))
    except Exception as e:  # report every page, then fail the run
        return False, f"{src_dir.name:22} FAILED: {e}"
    return True, f"{src_dir.name:22} {len(page.colors):4} regions {page.small:3} small  {', '.join(page.problems)}"


def self_check() -> None:
    """A red square with a gap in its outline and a shaded side, holding a yellow disc no
    outline surrounds, on blue."""
    art = np.full((1024, 1024, 3), (235, 206, 160), np.uint8)
    cv2.rectangle(art, (200, 200), (820, 820), (40, 40, 220), -1)
    cv2.rectangle(art, (700, 200), (820, 820), (30, 30, 170), -1)
    cv2.circle(art, (450, 500), 140, (60, 220, 250), -1)
    cv2.rectangle(art, (200, 200), (820, 820), (0, 0, 0), 8)
    cv2.rectangle(art, (196, 400), (206, 480), (235, 206, 160), -1)
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "check.png"
        cv2.imwrite(str(src), art)
        page = make_page(src)
        out = Path(tmp) / "out"
        save_page(page, out)
        assert Image.open(out / "lineart.png").mode == "P", "line art must stay 4-bit indexed (spec §6)"
        line = np.asarray(Image.open(out / "lineart.png").convert("RGBA"))
        labels = np.asarray(Image.open(out / "regions.png"))
        hexes = json.loads((out / "sample.json").read_text())
    # The square, 196…824 with its outline, fills the page inside the margin.
    at = lambda x, y: tuple(round(CANVAS * (MARGIN + (v - 196) / 628 * (1 - 2 * MARGIN))) for v in (y, x))
    assert labels.dtype == np.uint8 and labels.shape == (CANVAS, CANVAS)
    assert np.unique(labels).tolist() == [1, 2, 3], "background, square, disc; the shaded side is square"
    assert labels[5, 5] == 1 and labels[at(300, 300)] == labels[at(760, 500)] == 2 and labels[at(450, 500)] == 3
    assert line[..., 3].max() == 255 and line[..., :3].max() == 0
    # Closed although the outline has a gap, and around the disc that never had one.
    crossing = lambda x, y: line[at(x, y)[0], at(x - 14, y)[1]:at(x + 14, y)[1], 3].max()
    assert crossing(201, 440) == 255 and crossing(310, 500) == 255
    assert hexes[0] == "#A0CEEB" and hexes[2] == "#FADC3C", hexes
    assert page.problems == [], page.problems
    print("self-check ok")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--only", nargs="*", help="page dirs to rebuild (default: all)")
    parser.add_argument("--self-check", action="store_true")
    args = parser.parse_args()
    if args.self_check:
        self_check()
        return 0

    dirs = sorted(p for c in SOURCES.iterdir() if c.is_dir() for p in c.iterdir() if p.is_dir())
    names = [d.name for d in dirs]
    if len(set(names)) != len(names):
        print(f"page IDs used twice: {sorted({n for n in names if names.count(n) > 1})}", file=sys.stderr)
        return 1
    if args.only:
        dirs = [d for d in dirs if d.name in args.only]
    elif OUT.exists():
        # A full build owns the output: pages whose source was removed must go too.
        shutil.rmtree(OUT)
    built = 0
    with ProcessPoolExecutor(8) as pool:
        for ok, line in pool.map(build, dirs):
            built += ok
            print(line, flush=True)
    print(f"{built}/{len(dirs)} pages built → {OUT.relative_to(ROOT)}")
    return 0 if built == len(dirs) else 1


if __name__ == "__main__":
    sys.exit(main())
