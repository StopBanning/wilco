"""Draws Wilco's logo files from code, so every shape is exact and can be changed in one place.

    python3 -I brand/make.py      writes brand/*.svg, assets/mark.svg and brand/sheet.html

The mark: a w whose last stroke rises into a tick ("will comply": heard, and done). It is the app icon, the favicon
and the light on the on-screen pill. The full logo puts a speech bubble with a pointer in it (you say it, it clicks)
beside the wordmark. The wordmark is drawn from the same rounded stroke as the mark, not set in a font.
"""
import math, pathlib

HERE = pathlib.Path(__file__).resolve().parent
INK, PAPER = "#0b0d12", "#ffffff"
GREEN, CYAN = "#34f5a0", "#25b8ff"

# ---------- shapes (each in its own 100-unit box)
W_TICK = [(14, 41), (30.5, 72), (47, 46), (63.5, 72), (88, 24)]
W_STROKE = 13


def w_tick(col):
    return (f'<path d="M{" L".join(f"{x},{y}" for x, y in W_TICK)}" fill="none" stroke="{col}" '
            f'stroke-width="{W_STROKE}" stroke-linecap="round" stroke-linejoin="round"/>')


def cursor_pts(x, y, k):
    p = [(0, 0), (0, 31), (7.6, 24), (12.8, 35.6), (18.6, 33), (13.6, 21.8), (23.4, 21.6)]
    return " ".join(f"{x + a * k:.2f},{y + b * k:.2f}" for a, b in p)


def bubble(col, mid):
    """The speech bubble with a pointer cut out of it (the background shows through the pointer)."""
    cx, cy, r = 54, 45, 35
    a1, a2 = math.radians(122), math.radians(158)
    p1 = (cx + r * math.cos(a1), cy + r * math.sin(a1)); p2 = (cx + r * math.cos(a2), cy + r * math.sin(a2))
    shape = (f'<circle cx="{cx}" cy="{cy}" r="{r}"/>'
             f'<path d="M{p1[0]:.1f},{p1[1]:.1f} Q33,80 15,89 Q27,72 {p2[0]:.1f},{p2[1]:.1f} Z"/>')
    cur = f'<polygon points="{cursor_pts(46.5, 27, 1.02)}" stroke-width="3" stroke-linejoin="round"/>'
    defs = (f'<mask id="{mid}"><rect x="-10" y="-10" width="120" height="120" fill="#fff"/>'
            f'<g fill="#000" stroke="#000">{cur}</g></mask>')
    return defs, f'<g fill="{col}" mask="url(#{mid})">{shape}</g>'


def wordmark(col, dot):
    """'wilco' in one rounded stroke; the w keeps the mark's rising tick; the i's dot is the listening light."""
    s, yt, yb, ya = 11, 15, 55, -6
    w = [(0, yt), (14, yb), (28, 25), (42, yb), (60, ya + 6)]
    parts = [f'<path d="M{" L".join(f"{x},{y}" for x, y in w)}"/>']
    x = 60 + 22
    parts.append(f'<path d="M{x},{yt} L{x},{yb}"/>'); idot = (x, ya + 2)
    x += 25
    parts.append(f'<path d="M{x},{ya} L{x},{yb}"/>')
    r = 20; cx = x + 17 + r; cy = (yt + yb) / 2
    a0, a1 = math.radians(-50), math.radians(50)
    sx, sy = cx + r * math.cos(a0), cy + r * math.sin(a0); ex, ey = cx + r * math.cos(a1), cy + r * math.sin(a1)
    parts.append(f'<path d="M{sx:.1f},{sy:.1f} A{r},{r} 0 1 0 {ex:.1f},{ey:.1f}"/>')
    ox = cx + 2 * r + 13
    parts.append(f'<circle cx="{ox}" cy="{cy}" r="{r}"/>')
    body = (f'<g fill="none" stroke="{col}" stroke-width="{s}" stroke-linecap="round" stroke-linejoin="round">'
            f'{"".join(parts)}</g><circle cx="{idot[0]}" cy="{idot[1]}" r="{s * 0.62:.2f}" fill="{dot}"/>')
    return body, (-s / 2, ya - s, ox + r + s / 2 + s / 2, yb - ya + 2 * s)


def gradient(gid, a=GREEN, b=CYAN):
    # one gradient across the whole 100-unit box, so the bubble and its tail share it without a seam
    return (f'<linearGradient id="{gid}" gradientUnits="userSpaceOnUse" x1="12" y1="88" x2="88" y2="12">'
            f'<stop offset="0" stop-color="{a}"/><stop offset="1" stop-color="{b}"/></linearGradient>')


def svg(vb, body, defs="", label="Wilco", w=None, h=None):
    size = f' width="{w}" height="{h}"' if w else ""
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{vb}"{size} role="img" aria-label="{label}">'
            f'<title>{label}</title><defs>{defs}</defs>{body}</svg>')


# ---------- files
def icon(p="i"):
    """App icon: the tick-w in green to blue on near-black, with a soft top sheen and a hairline edge."""
    defs = (f'<linearGradient id="{p}bg" x1="0" y1="0" x2=".3" y2="1"><stop offset="0" stop-color="#1c2230"/>'
            f'<stop offset="1" stop-color="#06070b"/></linearGradient>'
            f'<linearGradient id="{p}sh" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity=".2"/>'
            f'<stop offset=".5" stop-color="#fff" stop-opacity="0"/></linearGradient>' + gradient(f"{p}fg"))
    body = (f'<rect width="100" height="100" rx="22.5" fill="url(#{p}bg)"/>'
            f'<g transform="translate(14 14) scale(.72)">{w_tick(f"url(#{p}fg)")}</g>'
            f'<rect width="100" height="100" rx="22.5" fill="url(#{p}sh)"/>'
            f'<rect x=".5" y=".5" width="99" height="99" rx="22" fill="none" stroke="#fff" stroke-opacity=".14"/>')
    return svg("0 0 100 100", body, defs, "Wilco")


def mark(col, grad=False, p="m"):
    vb = "7 17 88 62"                                # the tick-w's own bounds, stroke included
    if grad:
        return svg(vb, w_tick(f"url(#{p}g)"), gradient(f"{p}g"), "Wilco")
    return svg(vb, w_tick(col), "", "Wilco")


def logo(word_col, bubble_fill, dot=GREEN, p="l"):
    """The full logo: the pointer bubble, then the wordmark, sized so the x-height is about half the bubble."""
    bd, bb = bubble(bubble_fill if not bubble_fill.startswith("grad") else f"url(#{p}g)", f"{p}m")
    defs = bd + (gradient(f"{p}g") if bubble_fill.startswith("grad") else "")
    wb, (x, y, w, hh) = wordmark(word_col, dot)
    k = 70 / hh
    width = 100 + 16 + w * k
    body = f'{bb}<g transform="translate({116 - x * k:.2f} {15 - y * k:.2f}) scale({k:.4f})">{wb}</g>'
    return svg(f"10 5 {width - 10:.1f} 90", body, defs, "Wilco")


FILES = {
    "icon.svg": icon(),
    "mark.svg": mark(INK),
    "mark-white.svg": mark(PAPER),
    "mark-color.svg": mark(None, grad=True),
    "logo.svg": logo(INK, "grad"),                  # on light backgrounds
    "logo-dark.svg": logo(PAPER, "grad", p="d"),    # on dark backgrounds
    "logo-mono.svg": logo(INK, INK, INK, p="o"),
    "logo-mono-white.svg": logo(PAPER, PAPER, PAPER, p="w"),
}

if __name__ == "__main__":
    for name, text in FILES.items():
        (HERE / name).write_text(text + "\n")
    # the on-screen pill tints this shape with the state's colour (green hearing, blue working...): white on clear
    (HERE.parent / "assets" / "mark.svg").write_text(mark(PAPER) + "\n")
    print("wrote", ", ".join(FILES), "and assets/mark.svg")
