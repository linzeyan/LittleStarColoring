# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "opencv-python-headless", "pillow"]
# ///
"""Draw coloring page candidates, check them, and pick one per page.

LineArt/SOURCES.md is the input: its style lines (quoted, each led by the categories or
single category/page it styles; a page's own line wins) and its table of
page | subject | colors | names | seed. Everything but `pick` writes scratch under
LineArt/candidates/ (not committed).

  generate   draws each page's seeds → candidates/<page>-sN.png
  review     builds every candidate as the app would get it → candidates/lines/<page>-sN.png,
             sheets of drawing | lines | example coloring, and checks.json
  blind      asks a local vision model what the lines of each passing candidate show,
             without telling it → candidates/blind.jsonl
  report     one line per page: which seeds pass both, and why the others don't
  pick       the table's seed → LineArt/sources/<category>/<page>/<slug>.webp

Usage: uv run tools/generate_pages.py {generate,review,blind,report,pick}
           [--only NN-slug ...] [--seeds 1 2] [--picked]

generate and blind call the draw-image and check-image skills' scripts, which own the
models: ~/.claude/skills/{draw-image/scripts/draw.py,check-image/scripts/blind.py}.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from build_pages import make_page, sheet  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
SOURCES_MD = ROOT / "LineArt" / "SOURCES.md"
SOURCES = ROOT / "LineArt" / "sources"
CANDIDATES = ROOT / "LineArt" / "candidates"
LINES = CANDIDATES / "lines"
CHECKS = CANDIDATES / "checks.json"
BLIND = CANDIDATES / "blind.jsonl"
SKILLS = Path.home() / ".claude" / "skills"
DRAW = [Path.home() / ".local/share/uv/tools/mlx-gen/bin/python", "-I", SKILLS / "draw-image/scripts/draw.py"]
LOOK = [Path.home() / ".local/share/assistant/venv/bin/python", "-I", SKILLS / "check-image/scripts/blind.py"]


@dataclass
class Row:
    category: str
    page: str
    subject: str
    colors: str
    names: list[str]
    seed: int | None
    style: str
    wanted: str = "*"

    @property
    def prompt(self) -> str:
        colors, background = re.fullmatch(r"(.+?),? ?on (.+)", self.colors).groups()
        return self.style.format(subject=self.subject, colors=colors, background=background)

    def candidates(self) -> list[Path]:
        return sorted(CANDIDATES.glob(f"{self.page}-s{self.wanted}.png"), key=lambda p: int(p.stem.rpartition("-s")[2]))


def read_sources() -> list[Row]:
    styles, rows = {}, []
    for line in SOURCES_MD.read_text(encoding="utf-8").splitlines():
        if m := re.fullmatch(r"> ((?:\d\d-[a-z-]+(?:/\d\d-[a-z0-9-]+)? ?)+): (.+)", line):
            styles |= dict.fromkeys(m[1].split(), m[2].strip())
        elif m := re.fullmatch(r"\| (\d\d-[a-z-]+)/(\d\d-[a-z0-9-]+) \| (.+?) \| (.+?) \| (.+?) \| (\d*) *\|", line):
            style = styles.get(f"{m[1]}/{m[2]}") or styles.get(m[1])
            if style is None:
                sys.exit(f"no style line for: {m[1]}")
            rows.append(Row(m[1], m[2], m[3], m[4], m[5].split(", "), int(m[6]) if m[6] else None, style))
    return rows


def generate(rows: list[Row], seeds: list[int]) -> int:
    CANDIDATES.mkdir(parents=True, exist_ok=True)
    jobs = CANDIDATES / "jobs.jsonl"
    jobs.write_text("".join(json.dumps({"id": r.page, "prompt": r.prompt, "seeds": seeds}) + "\n" for r in rows),
                    encoding="utf-8")
    return subprocess.run([*DRAW, jobs, CANDIDATES]).returncode


def encode(png: Path, webp: Path) -> Path:
    cv2.imwrite(str(webp), cv2.imread(str(png)), [cv2.IMWRITE_WEBP_QUALITY, 95])
    return webp


def examine(png: Path) -> tuple[str, list[str], np.ndarray]:
    cv2.setNumThreads(2)
    page = make_page(encode(png, LINES / f"{png.stem}.webp"))
    lines = cv2.resize(page.lines(), (768, 768), interpolation=cv2.INTER_AREA)
    cv2.imwrite(str(LINES / png.name), lines)
    strip = sheet(page, 300)
    note = f"{png.stem} {len(page.colors)}r {page.small}s {', '.join(page.problems)}"
    cv2.putText(strip, note, (6, 16), cv2.FONT_HERSHEY_SIMPLEX, 0.5, (0, 0, 200) if page.problems else (0, 110, 0), 1,
                cv2.LINE_AA)
    return png.stem, page.problems, strip


def review(rows: list[Row]) -> int:
    """Two pages' candidates side by side, eight rows a sheet."""
    LINES.mkdir(parents=True, exist_ok=True)
    checks = json.loads(CHECKS.read_text()) if CHECKS.exists() else {}
    pngs = [png for row in rows for png in row.candidates()]
    strips = []
    with ProcessPoolExecutor(8) as pool:
        for stem, problems, strip in pool.map(examine, pngs):
            checks[stem] = problems
            strips.append(strip)
    CHECKS.write_text(json.dumps(checks, indent=0, sort_keys=True))
    for old in CANDIDATES.glob("review-*.jpg"):
        old.unlink()
    for n in range(0, len(strips), 12):
        batch = strips[n:n + 12]
        batch += [np.full_like(batch[0], 255)] * (len(batch) % 2)
        cv2.imwrite(str(CANDIDATES / f"review-{n // 12 + 1:02}.jpg"),
                    np.vstack([np.hstack(batch[i:i + 2]) for i in range(0, len(batch), 2)]))
    print(f"{len(strips)} candidates, {sum(not checks[p.stem] for p in pngs)} pass the automatic checks → "
          f"{CANDIDATES.relative_to(ROOT)}/review-*.jpg")
    return 0


def blind(rows: list[Row]) -> int:
    checks = json.loads(CHECKS.read_text())
    jobs = CANDIDATES / "blind-jobs.jsonl"
    jobs.write_text("".join(
        json.dumps({"id": png.stem, "image": str(LINES / png.name), "expect": row.names}) + "\n"
        for row in rows for png in row.candidates() if checks.get(png.stem) == []), encoding="utf-8")
    return subprocess.run([*LOOK, jobs, BLIND]).returncode


def report(rows: list[Row]) -> int:
    checks = json.loads(CHECKS.read_text())
    seen = {r["id"]: r for r in map(json.loads, BLIND.read_text().splitlines())} if BLIND.exists() else {}
    for row in rows:
        verdicts = []
        for png in row.candidates():
            problems = checks.get(png.stem, ["not reviewed"]) or seen.get(png.stem, {"reasons": ["not asked"]})["reasons"]
            verdicts.append(f"{png.stem.rpartition('-')[2]} {'ok' if not problems else '; '.join(problems)}")
        print(f"{'ok  ' if any(v.endswith(' ok') for v in verdicts) else 'NONE'} {row.page}: {' | '.join(verdicts)}")
    return 0


def pick(rows: list[Row]) -> int:
    unpicked = [row.page for row in rows if row.seed is None]
    if unpicked:
        print(f"no seed picked for: {' '.join(unpicked)}", file=sys.stderr)
        return 1
    for row in rows:
        dst = SOURCES / row.category / row.page
        dst.mkdir(parents=True, exist_ok=True)
        for old in dst.glob("*.*"):
            old.unlink()
        encode(CANDIDATES / f"{row.page}-s{row.seed}.png", dst / f"{row.page[3:]}.webp")
    print(f"{len(rows)} pages picked → {SOURCES.relative_to(ROOT)}; now `make pages`")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["generate", "review", "blind", "report", "pick"])
    parser.add_argument("--only", nargs="*", help="page IDs (default: all)")
    parser.add_argument("--seeds", nargs="*", type=int, default=[1, 2], help="for generate")
    parser.add_argument("--picked", action="store_true", help="review, blind, report: only the seeds in the table")
    args = parser.parse_args()
    rows = read_sources()
    if args.only:
        unknown = set(args.only) - {row.page for row in rows}
        if unknown:
            sys.exit(f"not in SOURCES.md: {' '.join(sorted(unknown))}")
        rows = [row for row in rows if row.page in args.only]
    if args.picked:
        rows = [row for row in rows if row.seed is not None]
        for row in rows:
            row.wanted = str(row.seed)
    if args.command == "generate":
        return generate(rows, args.seeds)
    return {"review": review, "blind": blind, "report": report, "pick": pick}[args.command](rows)


if __name__ == "__main__":
    sys.exit(main())
