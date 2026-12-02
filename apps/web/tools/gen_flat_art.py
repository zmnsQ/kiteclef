"""Generate the flat SVG brand art used by the web app and brand kit.

The geometry mirrors apps/client/lib/ui/flat_art.dart so the desktop client,
the website/PWA and the brand kit share one illustration system.

    python3 apps/web/tools/gen_flat_art.py assets/brand/flat apps/web/public/assets
"""

import pathlib
import sys

PRIMARY = "#D63F2A"
INK = "#0F172A"
LINE = "#E4E7EC"
PANEL2 = "#F2F4F7"
SELECTED = "#FDEFEB"
SKY = "#2E90FA"
FACETS = [
    ((53, 5), (22, 22), (36.5, 27), "#C2351F"),
    ((53, 5), (36.5, 27), (45.5, 32.5), "#E5533B"),
    ((22, 22), (30, 40), (36.5, 27), "#F8B44B"),
    ((36.5, 27), (30, 40), (45.5, 32.5), "#F0705A"),
]
TINTS = {
    "macos": ("#F0F3FF", "#E0E7FF", "#C7D2FE"),
    "windows": ("#EFF8FF", "#D1E9FF", "#B2DDFF"),
    "linux": ("#FFF6ED", "#FFEAD5", "#FDDCAB"),
    "android": ("#EDFCF2", "#D3F8DF", "#AAF0C4"),
    "default": ("#F7F8FA", "#F2F4F7", "#E4E7EC"),
}


def kite(cx, cy, r):
    s = 2 * r / 35

    def pts(tri):
        return " ".join(f"{cx + (x - 37.5) * s:.2f},{cy + (y - 22.5) * s:.2f}" for x, y in tri)

    return "".join(f'<polygon points="{pts(f[:3])}" fill="{f[3]}"/>' for f in FACETS)


def dots(x0, x1, y0, y1, gap, r, fill):
    out = [f'<g fill="{fill}">']
    x = x0
    while x < x1:
        y = y0
        while y < y1:
            out.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{r:.1f}"/>')
            y += gap
        x += gap
    out.append("</g>")
    return "".join(out)


def cover(name, w=800, h=500):
    base, soft, deep = TINTS[name]
    kx, ky, r = w * 0.82, h * 0.3, min(max(h * 0.085, 6), 42)
    return "\n".join(
        [
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" preserveAspectRatio="xMidYMid slice">',
            f'<rect width="{w}" height="{h}" fill="{base}"/>',
            f'<circle cx="{w * .9:.1f}" cy="{h * .08:.1f}" r="{h * .78:.1f}" fill="{soft}"/>',
            f'<circle cx="{w * 1.02:.1f}" cy="{h * .98:.1f}" r="{h * .5:.1f}" fill="{deep}" fill-opacity=".7"/>',
            f'<circle cx="{w * .04:.1f}" cy="{h * 1.04:.1f}" r="{h * .42:.1f}" fill="{soft}" fill-opacity=".8"/>',
            dots(w * 0.05, w * 0.27, h * 0.14, h * 0.58, 20, 1.6, deep),
            f'<path d="M{-w * .02:.1f} {h * .86:.1f} C{w * .3:.1f} {h * .62:.1f} {w * .58:.1f} {h:.1f} '
            f'{kx - r * .3:.1f} {ky + r:.1f}" fill="none" stroke="{PRIMARY}" stroke-opacity=".38" '
            f'stroke-width="2" stroke-linecap="round"/>',
            kite(kx, ky, r),
            "</svg>",
        ]
    )


def screen(rect, accent, soft, chart):
    x, y, w, h = rect
    u = min(w, h)
    out = [
        f'<rect x="{x:.1f}" y="{y + h * .035:.1f}" width="{w:.1f}" height="{h:.1f}" rx="{u * .07:.1f}" fill="#101828" fill-opacity=".04"/>',
        f'<rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="{u * .07:.1f}" fill="#fff" stroke="{LINE}" stroke-width="1.5"/>',
    ]
    bar = h * 0.14
    for i, c in enumerate(["#FDA29B", "#FEDF89", "#A6F4C5"]):
        out.append(f'<circle cx="{x + bar * .55 + i * bar * .42:.1f}" cy="{y + bar * .5:.1f}" r="{u * .022:.1f}" fill="{c}"/>')
    out.append(f'<line x1="{x:.1f}" y1="{y + bar:.1f}" x2="{x + w:.1f}" y2="{y + bar:.1f}" stroke="{LINE}" stroke-width="1.5"/>')
    left, top, right, bottom = x + u * 0.07, y + bar + u * 0.07, x + w - u * 0.07, y + h - u * 0.07
    side = (right - left) * 0.26
    out.append(f'<rect x="{left:.1f}" y="{top:.1f}" width="{side:.1f}" height="{bottom - top:.1f}" rx="{u * .03:.1f}" fill="{PANEL2}"/>')
    ml = left + side + (right - left) * 0.05
    mw, mh = right - ml, bottom - top
    out.append(f'<rect x="{ml:.1f}" y="{top:.1f}" width="{mw:.1f}" height="{mh:.1f}" rx="{u * .03:.1f}" fill="{soft}"/>')
    if chart:
        bars = [0.45, 0.7, 0.55, 0.9]
        bw = mw / (len(bars) * 2 + 1)
        for i, v in enumerate(bars):
            bl, bt, bb = ml + bw * (1 + i * 2), bottom - mh * 0.8 * v, bottom - mh * 0.1
            out.append(f'<rect x="{bl:.1f}" y="{bt:.1f}" width="{bw:.1f}" height="{bb - bt:.1f}" rx="{bw * .3:.1f}" fill="{accent}"/>')
    else:
        for i in range(3):
            ww = mw * (0.62 if i == 0 else 0.8 - i * 0.14)
            fill = accent if i == 0 else "#fff"
            out.append(
                f'<rect x="{ml + mw * .1:.1f}" y="{top + mh * (.22 + i * .24):.1f}" width="{ww:.1f}" '
                f'height="{mh * .1:.1f}" rx="{mh * .05:.1f}" fill="{fill}"/>'
            )
    for i in range(3):
        out.append(
            f'<rect x="{left + side * .18:.1f}" y="{top + mh * (.16 + i * .22):.1f}" width="{side * .64:.1f}" '
            f'height="{mh * .08:.1f}" rx="{mh * .04:.1f}" fill="{LINE}"/>'
        )
    return "".join(out)


def hero(w=800, h=500):
    m = min(w, h)
    ctrl = (w * 0.07, h * 0.5, w * 0.46, h * 0.34)
    remote = (w * 0.52, h * 0.16, w * 0.4, h * 0.3)
    kx, ky, r = w * 0.47, h * 0.2, m * 0.065
    fx, fy = ctrl[0] + ctrl[2] * 0.62, ctrl[1]
    dash = max(4, m * 0.02)
    cx, cy, c = remote[0] + remote[2] * 0.72, remote[1] + remote[3] * 0.62, m * 0.03
    return "\n".join(
        [
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" preserveAspectRatio="xMidYMid slice">',
            f'<rect width="{w}" height="{h}" fill="#F4F6FA"/>',
            f'<circle cx="{w * .78:.1f}" cy="{h * .26:.1f}" r="{m * .42:.1f}" fill="#E8EEFF"/>',
            f'<circle cx="{w * .14:.1f}" cy="{h * .86:.1f}" r="{m * .3:.1f}" fill="{SELECTED}"/>',
            dots(w * 0.06, w * 0.32, h * 0.08, h * 0.36, max(10, m * 0.045), max(1, m * 0.005), "#D5DCEF"),
            f'<path d="M{fx:.1f} {fy:.1f} C{fx - w * .1:.1f} {fy - h * .14:.1f} {kx + w * .06:.1f} {ky + h * .2:.1f} '
            f'{kx - r * .35:.1f} {ky + r * 1.05:.1f}" fill="none" stroke="{PRIMARY}" '
            f'stroke-width="{max(1.5, m * .008):.1f}" stroke-linecap="round"/>',
            f'<path d="M{kx + r * .9:.1f} {ky - r * .2:.1f} Q{remote[0] - w * .02:.1f} {ky - h * .05:.1f} '
            f'{remote[0] + remote[2] * .08:.1f} {remote[1] - h * .01:.1f}" fill="none" stroke="{SKY}" '
            f'stroke-opacity=".55" stroke-width="{max(1.2, m * .006):.1f}" stroke-linecap="round" '
            f'stroke-dasharray="{dash:.1f} {dash * .8:.1f}"/>',
            screen(remote, "#84ADFF", "#EEF4FF", True),
            screen(ctrl, PRIMARY, "#FFF4F1", False),
            f'<path d="M{cx:.1f} {cy:.1f} L{cx:.1f} {cy + c * 1.6:.1f} L{cx + c * .45:.1f} {cy + c * 1.15:.1f} '
            f'L{cx + c * 1.1:.1f} {cy + c * 1.1:.1f} Z" fill="{INK}"/>',
            kite(kx, ky, r),
            "</svg>",
        ]
    )


MARK = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <path d="M30 40 C27.5 44.5 22 43 20.5 47.5 C19 52.5 24.5 56.5 27 52.5 C29.5 48.5 24 45 19.5 48.5 C16 51.5 14.5 56 12.5 59.5" fill="none" stroke="#D63F2A" stroke-width="3.2" stroke-linecap="round" stroke-linejoin="round"/>
  <path d="M53 5 L22 22 L36.5 27 Z" fill="#C2351F"/>
  <path d="M53 5 L36.5 27 L45.5 32.5 Z" fill="#E5533B"/>
  <path d="M22 22 L30 40 L36.5 27 Z" fill="#F8B44B"/>
  <path d="M36.5 27 L30 40 L45.5 32.5 Z" fill="#F0705A"/>
</svg>
"""

if __name__ == "__main__":
    for target in map(pathlib.Path, sys.argv[1:]):
        target.mkdir(parents=True, exist_ok=True)
        (target / "login_hero.svg").write_text(hero() + "\n")
        (target / "mark.svg").write_text(MARK)
        for name in TINTS:
            (target / f"cover_{name}.svg").write_text(cover(name) + "\n")
