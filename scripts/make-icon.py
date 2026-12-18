#!/usr/bin/env python3
"""Generates the app icon, App/AppIcon.icon, in Icon Composer's format.

    scripts/make-icon.py [output.icon]

A silver Liquid Glass disc (the image) on navy breaks up at its lower edge into
fragments that fall onto a floor. A beam of light crosses behind the disc, so the glass
has something to visibly bend. Every layer is an SVG; the system adds the glass effects.

Icon Composer allows at most four groups, so the floor, the beam and its glow share one.
Open the result in Icon Composer to fine-tune it; rerunning this script overwrites it.
Uses only Python's standard library.
"""

import json
import math
import shutil
import sys
from pathlib import Path

SIZE = 1024  # The canvas Icon Composer expects, in points.

# Colours, as Icon Composer writes them.
NAVY = "0.07059,0.10980,0.24314"  # The background.
FLOOR = "0.17647,0.23529,0.41176"  # A step lighter than the background.
SILVER = "0.72157,0.74118,0.77647"  # The disc and its pieces.
WHITE = "1.00000,1.00000,1.00000"
LIGHT = "0.70588,0.78431,1.00000"  # The beam, at its brightest.

# The disc.
CENTRE = (512, 436)
RADIUS = 320
HOLE = 66
HUB = 132  # The clear ring around the hole.

# Its broken lower edge: the disc is split into columns, and each is cut off this far
# below the centre (None leaves the column whole). The steps are then rounded off.
COLUMNS = 12
CUTS = [None, None, None, 267, 233, 252, 218, 243, 226, 271, None, None]
ROUNDING = 17  # Half-width of the moving average that softens the steps, in samples.

# The fragments: for each broken column, where along the fall each piece is (0 at the
# break, 1 just above the floor). Pieces shrink and drift towards the middle as they fall.
FALL = {3: [0.2, 0.62], 4: [0.4, 0.85], 5: [0.12, 0.5, 0.88], 6: [0.28, 0.7],
        7: [0.1, 0.48, 0.86], 8: [0.32, 0.74], 9: [0.18, 0.6]}
FALL_END = 895  # Where the last pieces land.
PIECE = 42  # The largest piece's size; the smallest is 45% of it.

# The floor: its top edge, which curves down this far at the canvas's sides.
FLOOR_TOP = 850
FLOOR_CURVE = 40

# The beam: from beyond the bottom-left corner to the top right at 45°, through the
# disc's centre, widening as it goes. The glow is a wider, fainter copy.
BEAM_FROM, BEAM_TO = -720, 820  # Distances from the disc's centre, along the beam.
BEAM_WIDTH = (40, 190)
GLOW_WIDTH = (110, 380)


# Shapes, as lists of points.

def arc(cx, cy, r, start, end, steps=24):
    return [(cx + r * math.cos(start + (end - start) * i / steps),
             cy + r * math.sin(start + (end - start) * i / steps)) for i in range(steps + 1)]


def circle(r, cx, cy, steps=128):
    return [(cx + r * math.cos(2 * math.pi * i / steps),
             cy + r * math.sin(2 * math.pi * i / steps)) for i in range(steps)]


def rounded_square(cx, cy, size, corner):
    x0, y0, x1, y1 = cx - size / 2, cy - size / 2, cx + size / 2, cy + size / 2
    return (arc(x1 - corner, y0 + corner, corner, -math.pi / 2, 0, 12)
            + arc(x1 - corner, y1 - corner, corner, 0, math.pi / 2, 12)
            + arc(x0 + corner, y1 - corner, corner, math.pi / 2, math.pi, 12)
            + arc(x0 + corner, y0 + corner, corner, math.pi, 1.5 * math.pi, 12))


def path(points):
    return "M" + " L".join(f"{x:.1f} {y:.1f}" for x, y in points) + " Z"


def simplified(points, tolerance=0.05):
    """Drops points that lie on the line between their neighbours."""
    kept = [points[0]]
    for here, after in zip(points[1:-1], points[2:]):
        (x0, y0), (x1, y1), (x2, y2) = kept[-1], here, after
        if abs((x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)) > tolerance:
            kept.append(here)
    return kept + [points[-1]]


# The layers.

def broken_disc():
    """The disc's outline, with its lower edge broken off in rounded steps."""
    cx, cy = CENTRE
    column = 2 * RADIUS / COLUMNS

    def depth(dx):  # How far below the centre the disc reaches at this column.
        cut = CUTS[min(max(int((dx + RADIUS) // column), 0), COLUMNS - 1)]
        half = math.sqrt(max(RADIUS * RADIUS - dx * dx, 0))
        return half if cut is None else min(half, cut)

    xs = [-RADIUS + i * 0.5 for i in range(int(4 * RADIUS) + 1)]
    top = [(cx + dx, cy - math.sqrt(max(RADIUS * RADIUS - dx * dx, 0))) for dx in xs]
    bottom = [cy + depth(dx) for dx in xs]
    smooth = []
    for i, dx in enumerate(xs):
        window = bottom[max(0, i - ROUNDING):i + ROUNDING + 1]
        rim = cy + math.sqrt(max(RADIUS * RADIUS - dx * dx, 0))
        smooth.append((cx + dx, min(sum(window) / len(window), rim)))  # Never past the rim.
    return simplified(top + smooth[::-1])


def fragments():
    cx, cy = CENTRE
    column = 2 * RADIUS / COLUMNS
    pieces = []
    for col, steps in FALL.items():
        offset = -RADIUS + (col + 0.5) * column  # The column's middle, from the centre.
        start = cy + CUTS[col] + 16
        for t in steps:
            size = PIECE * (1 - 0.55 * t)
            pieces.append(rounded_square(cx + offset * (1 - 0.7 * t), start + (FALL_END - start) * t,
                                         size, min(6, size / 5)))
    return pieces


def floor():
    edge = [(x, FLOOR_TOP + FLOOR_CURVE * ((x - SIZE / 2) / (SIZE / 2)) ** 2)
            for x in range(-40, SIZE + 41, 8)]
    return edge + [(SIZE + 40, SIZE + 40), (-40, SIZE + 40)]


def beam(widths):
    cx, cy = CENTRE
    along = (math.cos(math.radians(-45)), math.sin(math.radians(-45)))  # Up and to the right.
    across = (-along[1], along[0])

    def point(distance, side, width):
        return (cx + along[0] * distance + side * across[0] * width / 2,
                cy + along[1] * distance + side * across[1] * width / 2)

    start, end = widths
    return [point(BEAM_FROM, 1, start), point(BEAM_TO, 1, end),
            point(BEAM_TO, -1, end), point(BEAM_FROM, -1, start)]


def svg(comment, paths, rule="nonzero"):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{SIZE}" height="{SIZE}" '
            f'viewBox="0 0 {SIZE} {SIZE}">\n  <!-- {comment} -->\n'
            f'  <path fill="#FFFFFF" fill-rule="{rule}" d="{" ".join(path(p) for p in paths)}"/>\n</svg>\n')


def assets():
    hole = circle(HOLE, *CENTRE)
    return {
        "disc.svg": svg("The disc (the image), breaking up.", [broken_disc(), hole], "evenodd"),
        "hub.svg": svg("The disc's clear centre ring.", [circle(HUB, *CENTRE), hole], "evenodd"),
        "fragments.svg": svg("Pieces of the disc falling away.", fragments()),
        "floor.svg": svg("A floor across the bottom that the pieces land on.", [floor()]),
        "beam.svg": svg("A beam of light, bottom left to top right, for the glass to bend.",
                        [beam(BEAM_WIDTH)]),
        "glow.svg": svg("The beam's glow.", [beam(GLOW_WIDTH)]),
    }


# The icon's description, for Icon Composer.

def colour(rgb):
    return f"srgb:{rgb},1.00000"


def gradient(start, end, orientation):
    return {"linear-gradient": [colour(start), colour(end)], "orientation": orientation}


DOWN = {"start": {"x": 0.5, "y": 0.0}, "stop": {"x": 0.5, "y": 1.0}}
UP_RIGHT = {"start": {"x": 0, "y": 1}, "stop": {"x": 1, "y": 0}}


def glass_group(layers, shadow, translucency, refraction=None):
    group = {"layers": layers, "lighting": "individual",
             "shadow": {"kind": "neutral", "opacity": shadow}, "specular": True,
             "translucency": {"enabled": True, "value": translucency}}
    if refraction:
        depth, strength = refraction
        group["refractivity"] = {"depth": depth, "enabled": True, "strength": strength}
    return group


def layer(name, fill, glass=True, opacity=None):
    entry = {"glass": glass, "image-name": f"{name}.svg", "name": name}
    if opacity is not None:
        entry["opacity"] = opacity
    entry["fill"] = fill
    return entry


def description():
    silver = {"solid": colour(SILVER)}
    return {
        "fill": {"automatic-gradient": f"extended-srgb:{NAVY},1.00000"},
        "groups": [  # Front to back.
            glass_group([layer("hub", silver, opacity=0.5)], shadow=0.3, translucency=0.85),
            # Refraction is kept shallow: deeper, and the broken edge echoes inside the disc.
            glass_group([layer("disc", silver, opacity=0.5)], shadow=0.45, translucency=0.85,
                        refraction=(0.15, 1.0)),
            # Silver near the disc, white as the pieces reach the floor.
            glass_group([layer("fragments", gradient(SILVER, WHITE, DOWN), opacity=0.5)],
                        shadow=0.35, translucency=0.85),
            # The floor in glass; the beam and its glow flat behind it, fading into the navy.
            glass_group([layer("floor", {"solid": colour(FLOOR)}, opacity=1.0),
                         layer("beam", gradient(LIGHT, NAVY, UP_RIGHT), glass=False),
                         layer("glow", gradient(LIGHT, NAVY, UP_RIGHT), glass=False, opacity=0.3)],
                        shadow=0.45, translucency=0.3),
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }


def main():
    root = Path(__file__).resolve().parent.parent
    icon = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "App" / "AppIcon.icon"
    shutil.rmtree(icon / "Assets", ignore_errors=True)  # So no stale layers remain.
    (icon / "Assets").mkdir(parents=True)
    for name, content in assets().items():
        (icon / "Assets" / name).write_text(content)
    # Formatted the way Icon Composer saves it, so opening and saving changes little.
    (icon / "icon.json").write_text(json.dumps(description(), indent=2, separators=(",", " : ")) + "\n")
    print(f"Wrote {icon}")


if __name__ == "__main__":
    main()
