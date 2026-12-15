# Superdive icon family: a glass mouse pointer split down its spine into two planes (the "seam"),
# like a paper dart in a dive. Writes every variant SVG + PNG into assets/icons/, the macOS AppIcon.icns,
# the menu-bar template mark, preview.html, sheet.png and contrast.json, and replaces assets/icon.svg
# (Ink cut to its rounded tile, for the README).
# Usage (from the repo root): python3 -I tools/icons/make_icons.py
# The SVG part is standard library only; PNGs come from rsvg-convert, the icns from iconutil,
# the contact sheet from ImageMagick, the contrast maths from PIL. Every output is byte-for-byte
# reproducible: re-running the script leaves the tree unchanged.
# The app bundle should ship assets/icons/macos/AppIcon.icns as Contents/Resources/AppIcon.icns, so the
# hand-tuned 16 and 32 px drawings reach Finder and the Dock.
import base64, json, math, os, subprocess, sys, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))
OUT = os.path.join(ROOT, 'assets', 'icons')
os.makedirs(OUT, exist_ok=True)

# ---- glyph geometry -----------------------------------------------------------------------------
# u runs from the tip down the spine, v across it (+v = right wing). The spine sits 22.5 deg off
# vertical, so the left edge is exactly vertical and the right edge exactly 45 deg.
HALF = math.radians(22.5)
DV = (math.sin(HALF), math.cos(HALF))
EV = (math.cos(HALF), -math.sin(HALF))
TAN = math.tan(HALF)
P = dict(head=100.0, headR=106.0,      # right wing sits a little further out: the two barbs read equal
         notch=84.0, notchR=81.0,      # right notch raised: a steeper, longer right back edge
         tail=128.0, tw=16.0,
         gap=3.6, seam_start=34.0,     # the seam: a cut up the spine from the tail that stops short of the tip
         height=0.585)

def scr(u, v):
    return (u * DV[0] + v * EV[0], u * DV[1] + v * EV[1])

def outline_uv(p=P, gap=None):
    # One closed outline, clockwise on screen. With a gap, a slot runs from the tail end up the spine
    # to seam_start, splitting the stem and the lower head into two planes; the tip stays one point.
    w, wR, t, tw = p['head'] * TAN, p['headR'] * TAN, p['tail'], p['tw']
    g = (p['gap'] if gap is None else gap) / 2
    pts = [((0, 0), 4.6), ((p['headR'], wR), 4.0), ((p['notchR'], tw), 3.0), ((t, tw), 5.5)]
    if g > 0:
        pts += [((t, g), 0.9), ((p['seam_start'], g), g * 0.98), ((p['seam_start'], -g), g * 0.98), ((t, -g), 0.9)]
    pts += [((t, -tw), 5.5), ((p['notch'], -tw), 3.0), ((p['head'], -w), 5.5)]
    return pts

def fillet_points(verts):
    # Tangent points and arc midpoints of every rounded corner: the outline's true extent.
    out, n = [], len(verts)
    for i in range(n):
        (x, y), r = verts[i]
        (px, py), _ = verts[i - 1]; (nx, ny), _ = verts[(i + 1) % n]
        ax, ay = px - x, py - y; la = math.hypot(ax, ay); ax /= la; ay /= la
        bx, by = nx - x, ny - y; lb = math.hypot(bx, by); bx /= lb; by /= lb
        th = math.acos(max(-1, min(1, ax * bx + ay * by)))
        t = r / math.tan(th / 2)
        mx, my = ax + bx, ay + by; lm = math.hypot(mx, my) or 1; mx /= lm; my /= lm
        h = r / math.sin(th / 2) - r
        out += [(x + ax * t, y + ay * t), (x + bx * t, y + by * t), (x + mx * h, y + my * h)]
    return out

def placer(poly, height, ox=0.0, oy=0.0, size=1024):
    pts = fillet_points([(scr(*uv), r) for uv, r in poly])
    xs = [q[0] for q in pts]; ys = [q[1] for q in pts]
    k = height * size / (max(ys) - min(ys))
    bx = (min(xs) + max(xs)) / 2; by = (min(ys) + max(ys)) / 2
    tx = size / 2 - bx * k + ox; ty = size / 2 - by * k + oy
    return (lambda uv: (lambda q: (q[0] * k + tx, q[1] * k + ty))(scr(*uv))), k

def rounded(verts):
    n = len(verts); segs = []
    for i in range(n):
        (x, y), r = verts[i]
        (px, py), _ = verts[i - 1]; (nx, ny), _ = verts[(i + 1) % n]
        ax, ay = px - x, py - y; la = math.hypot(ax, ay); ax /= la; ay /= la
        bx, by = nx - x, ny - y; lb = math.hypot(bx, by); bx /= lb; by /= lb
        th = math.acos(max(-1, min(1, ax * bx + ay * by)))
        t = r / math.tan(th / 2)
        p1 = (x + ax * t, y + ay * t); p2 = (x + bx * t, y + by * t)
        cross = (x - px) * (ny - y) - (y - py) * (nx - x)
        segs.append((p1, p2, r, 1 if cross > 0 else 0))
    d = f'M{segs[0][1][0]:.2f},{segs[0][1][1]:.2f}'
    for i in range(1, n + 1):
        p1, p2, r, sw = segs[i % n]
        d += f'L{p1[0]:.2f},{p1[1]:.2f}A{r:.2f},{r:.2f} 0 0 {sw} {p2[0]:.2f},{p2[1]:.2f}'
    return d + 'Z'

def glyph(height=P['height'], ox=0.0, oy=0.0, gap=None, p=P, snap=None):
    # snap=(N, a, s): the drawing is shown at N px after the map x -> a + x * s (the macOS tile puts it
    # at a=100, s=824/1024). The tip vertex is moved to the nearest pixel corner, so the vertical left
    # edge sits on a whole pixel and the 45 deg edge runs on an even staircase.
    W = outline_uv(p, gap=0)
    F, k = placer(W, height, ox, oy)
    if snap:
        N, a, s = snap
        unit = 1024 / N
        X, Y = (a + c * s for c in F((0, 0)))
        dx = (round(X / unit) * unit - X) / s
        dy = (round(Y / unit) * unit - Y) / s
        F, k = placer(W, height, ox + dx, oy + dy)
    d = lambda poly: rounded([(F(uv), r * k) for uv, r in poly])
    # The right plane, as a big region right of the spine (clipped by the glyph where it is used).
    rp = [F(uv) for uv in ((-60, 0), (260, 0), (260, 240), (-60, 240))]
    return dict(S=d(outline_uv(p, gap=gap)), W=d(W), RP='M' + 'L'.join(f'{x:.1f},{y:.1f}' for x, y in rp) + 'Z',
                tip=F((0, 0)), tail=F((p['tail'], 0)), F=F, k=k)

GLY = glyph()
GS, GW = GLY['S'], GLY['W']
# Hand-tuned small drawings: a bolder pointer nudged 9 units right (the right plane's mass), a seam wide
# enough to stay open at 32 px, and none at 16 px, where a half-pixel seam would only grey the pointer.
# Each is pixel-snapped for the grid it is shown on: full bleed (ink-16/32) or the macOS tile (AppIcon-16/32).
MAC_A, MAC_S = 100, 824 / 1024
P16 = dict(P, tw=18.0)                 # a slightly thicker stem, so it stays two pixels wide at 16
SMALL32 = glyph(height=0.64, ox=9.0, gap=7.0, snap=(32, 0, 1))
SMALL16 = glyph(height=0.66, ox=9.0, gap=0, p=P16, snap=(16, 0, 1))
MSMALL32 = glyph(height=0.66, ox=9.0, gap=7.0, snap=(32, MAC_A, MAC_S))
MSMALL16 = glyph(height=0.72, ox=9.0, gap=0, p=P16, snap=(16, MAC_A, MAC_S))

# ---- tile pieces, the same recipes as Superscribe ---------------------------------------------------
def svg(defs, body):
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><defs>{defs}</defs>{body}</svg>'

def soft_top(id_, a):
    return (f'<radialGradient id="{id_}" cx="0.5" cy="-0.15" r="0.95"><stop offset="0" stop-color="#fff" stop-opacity="{a}"/>'
            '<stop offset="1" stop-color="#fff" stop-opacity="0"/></radialGradient>')

def rim(kind, color='#2a2522'):
    if kind == 'light':
        g = ('<linearGradient id="rimg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="0.52"/>'
             '<stop offset="0.5" stop-color="#fff" stop-opacity="0.3"/><stop offset="1" stop-color="#fff" stop-opacity="0.36"/></linearGradient>')
    elif kind == 'faint':
        g = ('<linearGradient id="rimg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="0.42"/>'
             '<stop offset="1" stop-color="#fff" stop-opacity="0.32"/></linearGradient>')
    else:
        g = (f'<linearGradient id="rimg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{color}" stop-opacity="0.3"/>'
             f'<stop offset="1" stop-color="{color}" stop-opacity="0.42"/></linearGradient>')
    return g, '<rect x="7" y="7" width="1010" height="1010" rx="228" fill="none" stroke="url(#rimg)" stroke-width="14"/>'

def two_planes(fill_l, fill_r, g=GLY):
    # The pointer in fill_l, its right plane in fill_r (the same colour for one-tone drawings).
    body = f'<path d="{g["S"]}" fill="{fill_l}"/>'
    if fill_r != fill_l:
        body += f'<g clip-path="url(#rp)"><path d="{g["S"]}" fill="{fill_r}"/></g>'
    return body

def rp_def(g=GLY):
    return f'<clipPath id="rp"><path d="{g["RP"]}"/></clipPath>'

def solid(bg_top, bg_bottom, fg, fg_r, glow=0.16, shade_a=0.28, rim_kind='light', rim_color='#2a2522'):
    g, r = rim(rim_kind, rim_color)
    defs = (f'<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{bg_top}"/><stop offset="1" stop-color="{bg_bottom}"/></linearGradient>'
            + soft_top('glow', glow) + g + rp_def() +
            f'<filter id="sh" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur in="SourceAlpha" stdDeviation="18"/><feOffset dy="16"/>'
            f'<feComponentTransfer><feFuncA type="linear" slope="{shade_a}"/></feComponentTransfer></filter>')
    return svg(defs, '<rect width="1024" height="1024" fill="url(#bg)"/><rect width="1024" height="1024" fill="url(#glow)"/>'
               f'<path d="{GW}" fill="#000" filter="url(#sh)"/>' + two_planes(fg, fg_r) + r)

# Glass pointer: a bright film on both planes, the right plane only a touch cooler (tinted glass, not
# metal), a rim that catches light top-left and bottom-right, a highlight near the tip and a soft drop.
def glass_defs(g=GLY, shade=0.1):
    tip, tail = g['tip'], g['tail']
    return ('<linearGradient id="hrim" x1="0.1" y1="0.05" x2="0.9" y2="0.95"><stop offset="0" stop-color="#fff" stop-opacity="1"/>'
            '<stop offset="0.35" stop-color="#fff" stop-opacity="0.55"/><stop offset="0.7" stop-color="#fff" stop-opacity="0.35"/>'
            '<stop offset="1" stop-color="#fff" stop-opacity="0.95"/></linearGradient>'
            '<linearGradient id="film" x1="0.2" y1="0" x2="0.8" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="0.96"/>'
            '<stop offset="1" stop-color="#fff" stop-opacity="0.88"/></linearGradient>'
            f'<linearGradient id="plane" gradientUnits="userSpaceOnUse" x1="{tip[0]:.1f}" y1="{tip[1]:.1f}" x2="{tail[0]:.1f}" y2="{tail[1]:.1f}">'
            f'<stop offset="0" stop-color="#5a524d" stop-opacity="{shade * 0.6:.3f}"/><stop offset="1" stop-color="#4d4a4c" stop-opacity="{shade:.3f}"/></linearGradient>'
            '<radialGradient id="hshade" cx="0.82" cy="0.9" r="0.55"><stop offset="0" stop-color="#2a2522" stop-opacity="0.2"/>'
            '<stop offset="1" stop-color="#2a2522" stop-opacity="0"/></radialGradient>'
            f'<clipPath id="cw"><path d="{g["S"]}"/></clipPath><clipPath id="rp"><path d="{g["RP"]}"/></clipPath>'
            '<filter id="blur40" x="-50%" y="-50%" width="200%" height="200%"><feGaussianBlur stdDeviation="40"/></filter>'
            '<filter id="drop" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="22"/><feOffset dy="20"/></filter>')

def glass_body(g=GLY, drop=0.45, rim_w=12, hl=0.7):
    hx, hy = g['F']((36, -14))
    return (f'<path d="{g["W"]}" fill="#000" opacity="{drop}" filter="url(#drop)"/>'
            f'<path d="{g["S"]}" fill="url(#film)"/>'
            f'<g clip-path="url(#rp)"><path d="{g["S"]}" fill="url(#plane)"/></g>'
            '<g clip-path="url(#cw)"><rect width="1024" height="1024" fill="url(#hshade)"/>'
            f'<ellipse cx="{hx:.1f}" cy="{hy:.1f}" rx="80" ry="120" transform="rotate(-22.5 {hx:.1f} {hy:.1f})" fill="#fff" opacity="{hl}" filter="url(#blur40)"/></g>'
            f'<g clip-path="url(#cw)"><path d="{g["S"]}" fill="none" stroke="url(#hrim)" stroke-width="{rim_w}" stroke-linejoin="round"/></g>')

def tile_rects(*ids):
    return ''.join(f'<rect width="1024" height="1024" fill="url(#{i})"/>' for i in ids)

# ---- variants -----------------------------------------------------------------------------------
ICONS = []

# Ink (default): darker glassy charcoal with faint warm/cool bokeh, lit glass pointer. The tile is
# measurably darker than Superscribe's Ink (mean L* about 16 against about 22, see contrast.json).
def ink_svg(g=GLY, small=False):
    _g, _r = rim('light')
    defs = (glass_defs(g, shade=0.05 if small else 0.1) + _g +
            '<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#231f1d"/><stop offset="1" stop-color="#0e0c0b"/></linearGradient>'
            '<radialGradient id="warm" cx="0.22" cy="0.18" r="0.62"><stop offset="0" stop-color="#c79a74" stop-opacity="0.18"/><stop offset="1" stop-color="#c79a74" stop-opacity="0"/></radialGradient>'
            '<radialGradient id="cool" cx="0.88" cy="0.86" r="0.62"><stop offset="0" stop-color="#6f93a8" stop-opacity="0.16"/><stop offset="1" stop-color="#6f93a8" stop-opacity="0"/></radialGradient>'
            + soft_top('glow', 0.11)
            + '<filter id="bokeh" x="-50%" y="-50%" width="200%" height="200%"><feGaussianBlur stdDeviation="26"/></filter>')
    # faint out-of-focus discs, warm upper left and cool lower right: depth behind the glass, never detail
    bokeh = '' if small else ('<g filter="url(#bokeh)"><circle cx="214" cy="236" r="118" fill="#d8a77c" opacity="0.10"/>'
                              '<circle cx="790" cy="300" r="74" fill="#c9b6a4" opacity="0.06"/>'
                              '<circle cx="812" cy="806" r="132" fill="#7fa3ba" opacity="0.09"/>'
                              '<circle cx="250" cy="842" r="60" fill="#8fa9b8" opacity="0.05"/></g>')
    return svg(defs, tile_rects('bg', 'warm', 'cool') + bokeh + tile_rects('glow') + glass_body(g, rim_w=18 if small else 12, hl=0.5 if small else 0.7) + _r)
ICONS.append(('ink', 'Ink', "The default: a darker glassy charcoal than Superscribe's Ink, faint warm and cool light, a glass pointer split down its spine.", ink_svg()))

# Ink Glass: Superscribe's InkGlass tile, a touch lighter, with the same glass pointer.
_g, _r = rim('light')
ICONS.append(('inkglass', 'Ink Glass', "Superscribe's Ink Glass tile: warmer ink, the same glass pointer.",
              svg(glass_defs() + _g + '<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#3d3531"/><stop offset="1" stop-color="#1f1b19"/></linearGradient>' + soft_top('glow', 0.16)
                  + '<radialGradient id="warm" cx="0.25" cy="0.2" r="0.6"><stop offset="0" stop-color="#c79a74" stop-opacity="0.35"/><stop offset="1" stop-color="#c79a74" stop-opacity="0"/></radialGradient>'
                  + '<radialGradient id="cool" cx="0.85" cy="0.85" r="0.6"><stop offset="0" stop-color="#6f93a8" stop-opacity="0.3"/><stop offset="1" stop-color="#6f93a8" stop-opacity="0"/></radialGradient>',
                  tile_rects('bg', 'warm', 'cool', 'glow') + glass_body() + _r)))

# Clear glass: the glass pointer over soft colour.
ICONS.append(('clear', 'Clear Glass', 'A glass pointer over soft colour. Icons cannot be see-through, so the glass is drawn.',
              svg(glass_defs() + _g + '<linearGradient id="bg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#25303c"/><stop offset="1" stop-color="#11151b"/></linearGradient>'
                  + '<radialGradient id="b1" cx="0.2" cy="0.18" r="0.55"><stop offset="0" stop-color="#b8835c" stop-opacity="0.6"/><stop offset="1" stop-color="#d6a076" stop-opacity="0"/></radialGradient>'
                  + '<radialGradient id="b2" cx="0.88" cy="0.4" r="0.55"><stop offset="0" stop-color="#4f7a95" stop-opacity="0.62"/><stop offset="1" stop-color="#5f8ca8" stop-opacity="0"/></radialGradient>'
                  + '<radialGradient id="b3" cx="0.35" cy="0.92" r="0.6"><stop offset="0" stop-color="#3f5f50" stop-opacity="0.66"/><stop offset="1" stop-color="#4e7060" stop-opacity="0"/></radialGradient>'
                  + soft_top('glow', 0.12),
                  tile_rects('bg', 'b1', 'b2', 'b3', 'glow') + glass_body() + _r)))

# Cream, Harbor, Grove: flat family tiles, the right plane one step lighter than the left.
ICONS.append(('cream', 'Cream', 'Cream canvas, ink pointer: the inverted mark.', solid('#faf7f4', '#e8dfd7', '#2a2522', '#4a423d', glow=0.5, shade_a=0.16, rim_kind='dark')))
ICONS.append(('harbor', 'Harbor', 'Soft sea blue, deep navy pointer.', solid('#bfe2f7', '#86bfe4', '#112636', '#22405a', glow=0.45, shade_a=0.2, rim_kind='dark', rim_color='#0d3a5c')))
ICONS.append(('grove', 'Grove', 'Soft green, deep green pointer.', solid('#c3ebd2', '#86cba3', '#0a281a', '#1a4630', glow=0.45, shade_a=0.2, rim_kind='dark', rim_color='#0c4a2c')))

# Today: pure black, white pointer, a faint light rim so it shows on a black desktop.
_tg, _tr = rim('faint')
ICONS.append(('today', 'Today', 'Pure black, white pointer, a faint light rim.', svg(_tg, '<rect width="1024" height="1024" fill="#000"/>' + two_planes('#fff', '#fff') + _tr)))

# Dark and Tinted: the pointer alone on transparent; the seam is what sets it apart from the system pointer.
DARK = svg('', two_planes('#f3eee9', '#f3eee9'))
TINTED = svg('', two_planes('#ffffff', '#ffffff'))

# ---- write SVGs, render PNGs --------------------------------------------------------------------
def render(src, dst, size):
    subprocess.run(['rsvg-convert', '-w', str(size), '-h', str(size), src, '-o', dst], check=True)

def write(name, s, size=1024):
    p = os.path.join(OUT, f'{name}.svg')
    open(p, 'w').write(s)
    render(p, os.path.join(OUT, f'{name}.png'), size)
    return p

for key, _, _, s in ICONS:
    write(key, s)
write('default-dark', DARK)
write('default-tinted', TINTED)
INK32, INK16 = ink_svg(SMALL32, small=True), ink_svg(SMALL16, small=True)
for sz, s in ((32, INK32), (16, INK16)):
    open(os.path.join(OUT, f'ink-{sz}.svg'), 'w').write(s)
    render(os.path.join(OUT, f'ink-{sz}.svg'), os.path.join(OUT, f'ink-{sz}.png'), sz)

# The README icon: Ink cut to its rounded tile, so the corners are transparent on GitHub's white and dark
# pages (the full-bleed master has opaque square corners). rx=235 is the outer edge of the rim's stroke.
def tile_clipped(s, rx=235):
    head, rest = s.split('<defs>', 1)
    defs, body = rest.split('</defs>', 1)
    body = body.rsplit('</svg>', 1)[0]
    return (f'{head}<defs>{defs}<clipPath id="tileclip"><rect width="1024" height="1024" rx="{rx}"/></clipPath></defs>'
            f'<g clip-path="url(#tileclip)">{body}</g></svg>')

open(os.path.join(ROOT, 'assets', 'icon.svg'), 'w').write(tile_clipped(ICONS[0][3]))

# ---- macOS AppIcon.icns ---------------------------------------------------------------------------
# Apple's macOS grid: the tile is 824x824 centred in 1024 (100 px margin), corner radius ~185, soft shadow.
def mac_icon(inner):
    body = inner.split('<defs>', 1)[1]
    defs, content = body.split('</defs>', 1)
    content = content.rsplit('</svg>', 1)[0]
    # drop the full-bleed rim, replace it with a rim that follows the macOS tile
    content = content.replace('<rect x="7" y="7" width="1010" height="1010" rx="228" fill="none" stroke="url(#rimg)" stroke-width="14"/>', '')
    s = 824 / 1024
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><defs>' + defs +
            '<clipPath id="mtile"><rect x="100" y="100" width="824" height="824" rx="185"/></clipPath>'
            '<filter id="mshadow" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="14"/><feOffset dy="10"/>'
            '<feComponentTransfer><feFuncA type="linear" slope="0.32"/></feComponentTransfer></filter></defs>'
            '<rect x="100" y="100" width="824" height="824" rx="185" fill="#000" filter="url(#mshadow)"/>'
            f'<g clip-path="url(#mtile)"><g transform="translate(100 100) scale({s:.6f})">{content}</g></g>'
            '<rect x="104.5" y="104.5" width="815" height="815" rx="180.5" fill="none" stroke="url(#rimg)" stroke-width="9"/></svg>')

MAC_DIR = os.path.join(OUT, 'macos')
os.makedirs(MAC_DIR, exist_ok=True)
MAC = mac_icon(ICONS[0][3])
# 16 and 32 get their own drawings, snapped for the macOS tile's 824/1024 scale and 100 px offset
# (a full-bleed drawing snapped for its own grid lands mid-pixel once it is shrunk onto the tile).
MAC32, MAC16 = mac_icon(ink_svg(MSMALL32, small=True)), mac_icon(ink_svg(MSMALL16, small=True))
open(os.path.join(MAC_DIR, 'AppIcon.svg'), 'w').write(MAC)
open(os.path.join(MAC_DIR, 'AppIcon-32.svg'), 'w').write(MAC32)
open(os.path.join(MAC_DIR, 'AppIcon-16.svg'), 'w').write(MAC16)
render(os.path.join(MAC_DIR, 'AppIcon.svg'), os.path.join(MAC_DIR, 'AppIcon.png'), 1024)
with tempfile.TemporaryDirectory() as tmp:
    iconset = os.path.join(tmp, 'AppIcon.iconset')
    os.makedirs(iconset)
    for base in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = base * scale
            src = {16: 'AppIcon-16.svg', 32: 'AppIcon-32.svg'}.get(px, 'AppIcon.svg')
            name = f'icon_{base}x{base}' + ('@2x' if scale == 2 else '') + '.png'
            render(os.path.join(MAC_DIR, src), os.path.join(iconset, name), px)
    subprocess.run(['iconutil', '-c', 'icns', iconset, '-o', os.path.join(MAC_DIR, 'AppIcon.icns')], check=True)
    # the 16 and 32 pt slots exactly as they ship, for the preview page
    SLOTS = {f'{n}{sfx}': open(os.path.join(iconset, f'icon_{n}x{n}{sfx}.png'), 'rb').read() for n in (16, 32) for sfx in ('', '@2x')}

# ---- menu-bar template mark ---------------------------------------------------------------------
# Hand-drawn on the pixel grid: left edge vertical on a whole pixel, the 45 deg edge on a clean
# staircase. @1x is solid; @2x cuts a 1 px seam down the spine so it is never mistaken for the cursor.
def menubar_svg(n, seam):
    # The same outline, scaled so the 45 deg edge runs a whole number of pixels from a tip on a pixel
    # corner: the left edge then sits exactly on a pixel line and the 45 deg edge is an even staircase.
    run, x0, y0 = (10, 4, 1) if n == 18 else (20, 8, 2)
    wing = scr(P['headR'], P['headR'] * TAN)
    k = run / wing[0]
    F = lambda uv: (lambda q: (x0 + q[0] * k, y0 + q[1] * k))(scr(*uv))
    gap = (1.15 / k) if seam else 0
    d = rounded([(F(uv), max(r * k, 0.05)) for uv, r in outline_uv(P, gap=gap)])
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {n} {n}" width="{n}" height="{n}"><path d="{d}" fill="#000"/></svg>'

MB_DIR = os.path.join(OUT, 'menubar')
os.makedirs(MB_DIR, exist_ok=True)
MB1, MB2 = menubar_svg(18, False), menubar_svg(36, True)
open(os.path.join(MB_DIR, 'MenuBarIcon.svg'), 'w').write(MB2.replace(' width="36" height="36"', ''))
with tempfile.TemporaryDirectory() as tmp:
    for name, s, px in (('MenuBarIcon.png', MB1, 18), ('MenuBarIcon@2x.png', MB2, 36)):
        src = os.path.join(tmp, f'mb{px}.svg')
        open(src, 'w').write(s)
        render(src, os.path.join(MB_DIR, name), px)

# ---- contrast check -----------------------------------------------------------------------------
from PIL import Image

def lum(c):
    def ch(x):
        x /= 255
        return x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4
    return 0.2126 * ch(c[0]) + 0.7152 * ch(c[1]) + 0.0722 * ch(c[2])

def ratio(a, b):
    la, lb = sorted((lum(a), lum(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)

def mean(px):
    n = len(px) or 1
    return tuple(sum(p[i] for p in px) / n for i in range(3))

MASK = Image.open(os.path.join(OUT, 'default-tinted.png')).convert('RGBA').split()[3]
BGS = [('black', (0, 0, 0)), ('dark', (0x1b, 0x1d, 0x24)), ('light', (0xee, 0xf0, 0xf3)), ('white', (255, 255, 255))]

def measure(key):
    im = Image.open(os.path.join(OUT, f'{key}.png')).convert('RGB')
    W = im.width
    glyph_px, tile_px = [], []
    m = MASK.load(); p = im.load()
    for y in range(0, W, 2):
        for x in range(0, W, 2):
            a = m[x, y]
            if a > 250: glyph_px.append(p[x, y])
            elif a == 0 and 180 < x < 860 and 150 < y < 880: tile_px.append(p[x, y])
    g_c = mean(glyph_px); t_c = mean(tile_px)
    edge = [p[x, y] for x in range(40, W - 40, 4) for y in (3, 8, W - 9, W - 4)] + \
           [p[x, y] for y in range(40, W - 40, 4) for x in (3, 8, W - 9, W - 4)]
    e_c = mean(edge)
    return dict(glyph=round(ratio(g_c, t_c), 2), glyph_lum=round(lum(g_c), 3), tile_lum=round(lum(t_c), 3),
                edge={k: round(ratio(e_c, c), 2) for k, c in BGS})

# Tile darkness: mean relative luminance and mean CIE L* over the whole tile, with the pointer and its
# drop shadow masked out (the pointer dilated by 35 px and smeared 30 px down) and the rim band skipped.
from PIL import ImageDraw, ImageFilter
LIN = [(i / 255) / 12.92 if i / 255 <= 0.04045 else ((i / 255 + 0.055) / 1.055) ** 2.4 for i in range(256)]
def lstar(Y): return 116 * Y ** (1 / 3) - 16 if Y > 216 / 24389 else Y * 24389 / 27
_m = MASK.point(lambda a: 255 if a else 0).filter(ImageFilter.MaxFilter(71))
_s = Image.new('L', _m.size, 0); _s.paste(_m, (0, 30))
_tile = Image.new('L', _m.size, 0)
ImageDraw.Draw(_tile).rounded_rectangle([18, 18, 1006, 1006], radius=214, fill=255)
DARK_MASK = [(x, y) for y in range(0, 1024, 2) for x in range(0, 1024, 2)
             if not _m.getpixel((x, y)) and not _s.getpixel((x, y)) and _tile.getpixel((x, y))]

def darkness(png):
    p = Image.open(png).convert('RGB').load()
    Ys = [0.2126 * LIN[c[0]] + 0.7152 * LIN[c[1]] + 0.0722 * LIN[c[2]] for c in (p[x, y] for x, y in DARK_MASK)]
    half = [y < 512 for _, y in DARK_MASK]
    Ls = [lstar(Y) for Y in Ys]
    top = [L for L, h in zip(Ls, half) if h]; bot = [L for L, h in zip(Ls, half) if not h]
    return dict(Y=round(sum(Ys) / len(Ys), 4), L=round(sum(Ls) / len(Ls), 1),
                L_top=round(sum(top) / len(top), 1), L_bottom=round(sum(bot) / len(bot), 1))

# Superscribe's own Ink and Ink Glass tiles, rebuilt from its recipes (tile, soft top light, rim; no glyph),
# measured with the same mask, so "darker than Superscribe" is a number rather than a feeling.
_lg, _lr = rim('light')
REFS = {
    'superscribe-ink': svg('<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#3d3632"/><stop offset="1" stop-color="#24201d"/></linearGradient>'
                           + soft_top('glow', 0.14) + _lg, tile_rects('bg', 'glow') + _lr),
    'superscribe-inkglass': svg('<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#3d3531"/><stop offset="1" stop-color="#1f1b19"/></linearGradient>' + soft_top('glow', 0.16)
                                + '<radialGradient id="warm" cx="0.25" cy="0.2" r="0.6"><stop offset="0" stop-color="#c79a74" stop-opacity="0.35"/><stop offset="1" stop-color="#c79a74" stop-opacity="0"/></radialGradient>'
                                + '<radialGradient id="cool" cx="0.85" cy="0.85" r="0.6"><stop offset="0" stop-color="#6f93a8" stop-opacity="0.3"/><stop offset="1" stop-color="#6f93a8" stop-opacity="0"/></radialGradient>' + _lg,
                                tile_rects('bg', 'warm', 'cool', 'glow') + _lr),
}
REF = {}
with tempfile.TemporaryDirectory() as tmp:
    for name, s in REFS.items():
        src, png = os.path.join(tmp, f'{name}.svg'), os.path.join(tmp, f'{name}.png')
        open(src, 'w').write(s)
        render(src, png, 1024)
        REF[name] = darkness(png)

M = {key: measure(key) for key, _, _, _ in ICONS}
for key in M:
    M[key]['tile'] = darkness(os.path.join(OUT, f'{key}.png'))
json.dump(dict(M, reference=REF), open(os.path.join(OUT, 'contrast.json'), 'w'), indent=1)
fails = []
for key, m in M.items():
    if m['glyph'] < 4.5: fails.append(f'{key}: pointer vs tile {m["glyph"]}:1 (needs 4.5)')
    for k, v in m['edge'].items():
        if v < 1.4: fails.append(f'{key}: edge vs {k} {v}:1 (needs 1.4)')
# The brief asks for a darker Ink than Superscribe's: at most L* 17 and at least 3 L* (a few JNDs) below it.
INK_L, SS_L, SSG_L = M['ink']['tile']['L'], REF['superscribe-ink']['L'], REF['superscribe-inkglass']['L']
if INK_L > 17 or INK_L > SS_L - 3:
    fails.append(f'ink: tile L* {INK_L} is not clearly darker than Superscribe Ink ({SS_L}); needs <= 17 and 3 below')
print('contrast:', 'all pass' if not fails else '\n  ' + '\n  '.join(fails))
print(f'darkness: Ink tile L* {INK_L} (Y {M["ink"]["tile"]["Y"]}) vs Superscribe Ink {SS_L} (Y {REF["superscribe-ink"]["Y"]}) '
      f'and Ink Glass {SSG_L} (Y {REF["superscribe-inkglass"]["Y"]})')

# ---- preview page -------------------------------------------------------------------------------
def b64(s): return base64.b64encode(s.encode()).decode()
def img(s, size, cls='ico', extra=''):
    return f'<img alt="" width="{size}" height="{size}" class="{cls}" style="{extra}" src="data:image/svg+xml;base64,{b64(s)}">'
def pimg(path, size, cls='ico'):
    data = base64.b64encode(open(path, 'rb').read()).decode()
    return f'<img alt="" width="{size}" height="{size}" class="{cls}" src="data:image/png;base64,{data}">'

cards = ''.join(f'<figure class="opt"><div class="tile">{img(s, 112)}</div><figcaption><b>{name}</b><span>{why}</span></figcaption></figure>'
                for key, name, why, s in ICONS)
cards += (f'<figure class="opt"><div class="tile" style="background:linear-gradient(180deg,#3a3a3c,#1c1c1e);border-radius:22.5%">{img(DARK, 112, "ico")}</div>'
          '<figcaption><b>Default Dark</b><span>The pointer alone in #f3eee9; the system draws the tile.</span></figcaption></figure>'
          f'<figure class="opt"><div class="tile" style="background:linear-gradient(180deg,#3a3a3c,#1c1c1e);border-radius:22.5%">{img(TINTED, 112, "ico")}</div>'
          '<figcaption><b>Default Tinted</b><span>The pointer alone in white; the system tints it.</span></figcaption></figure>')

def wall(cls, lbl):
    cells = ''.join(f'<div class="app">{img(s, 64)}<span class="{lbl}">{name}</span></div>' for _, name, _, s in ICONS)
    return f'<div class="home {cls}"><div class="grid">{cells}</div></div>'

dock = ''.join(f'<div class="dk">{img(s, 56, "mac")}</div>' for s in
               ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><rect x="100" y="100" width="824" height="824" rx="185" fill="#3b82f6"/></svg>',
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><rect x="100" y="100" width="824" height="824" rx="185" fill="#f5f5f7" stroke="#000" stroke-opacity="0.12" stroke-width="10"/></svg>'])
dock = (dock + f'<div class="dk on">{img(MAC, 56, "mac")}</div>' +
        '<div class="dk">' + img('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><rect x="100" y="100" width="824" height="824" rx="185" fill="#34c759"/></svg>', 56, 'mac') + '</div>')
def slot(n):  # an icns slot as it ships: the 1x PNG, and the @2x PNG on Retina screens
    d1, d2 = (base64.b64encode(SLOTS[k]).decode() for k in (f'{n}', f'{n}@2x'))
    return (f'<img alt="" width="{n}" height="{n}" class="mac" src="data:image/png;base64,{d1}" '
            f'srcset="data:image/png;base64,{d1} 1x, data:image/png;base64,{d2} 2x">')
sizes = ''.join(f'<div class="sz">{slot(px) if px in (16, 32) else img(MAC, px, "mac")}<span>{px}</span></div>' for px in (16, 32, 64, 128, 256))

mb1 = base64.b64encode(open(os.path.join(MB_DIR, 'MenuBarIcon.png'), 'rb').read()).decode()
mb2 = base64.b64encode(open(os.path.join(MB_DIR, 'MenuBarIcon@2x.png'), 'rb').read()).decode()
def menubar(theme):
    inv = 'filter:invert(1);' if theme == 'dark' else ''
    return (f'<div class="mbar {theme}"><span class="apple">&#63743;</span><b>Superdive</b><span>File</span><span>Edit</span><span>View</span>'
            f'<span class="sp"></span><img alt="" width="18" height="18" style="{inv}" src="data:image/png;base64,{mb2}">'
            f'<img alt="" width="18" height="18" style="{inv}image-rendering:pixelated" src="data:image/png;base64,{mb1}">'
            '<span>Tue 15 Dec 09:41</span></div>')

BGS_CSS = [('black', '#000000'), ('dark', '#1b1d24'), ('light', '#eef0f3'), ('white', '#ffffff')]
strips = ''.join(f'<div class="strip" style="background:{c}">' + ''.join(img(s, 48) for _, _, _, s in ICONS) +
                 f'<span class="bgname" style="color:{"#fff" if k in ("black", "dark") else "#1d1d1f"}">{k}</span></div>' for k, c in BGS_CSS)
def cell(v, need): return f'<td class="{"ok" if v >= need else "bad"}">{v:.1f}</td>'
rows = ''.join(f'<tr><th>{name}</th>' + cell(M[key]['glyph'], 4.5) + ''.join(cell(M[key]['edge'][k], 1.4) for k, _ in BGS_CSS)
               + f'<td>{M[key]["tile"]["L"]:.1f}</td></tr>' for key, name, _, _ in ICONS)
rows += ''.join(f'<tr class="ref"><th>{name}</th><td></td><td></td><td></td><td></td><td></td><td>{REF[key]["L"]:.1f}</td></tr>'
                for key, name in (('superscribe-ink', 'Superscribe Ink (tile only)'), ('superscribe-inkglass', 'Superscribe Ink Glass (tile only)')))

page = f'''<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Superdive icons</title><style>
:root {{ --fg: #ececec; --muted: color-mix(in oklab, var(--fg) 62%, transparent); --bg: #141416; }}
body {{ margin: 0; padding: 24px 16px 48px; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; color: var(--fg); background: var(--bg); }}
main {{ max-width: 980px; margin: 0 auto; }}
h1 {{ font-size: 24px; margin: 0 0 6px; letter-spacing: -0.01em; }}
h2 {{ font-size: 18px; margin: 4px 0 6px; }}
p.lead {{ margin: 0 0 14px; color: var(--muted); font-size: 14px; line-height: 20px; }}
section + section {{ margin-top: 32px; }}
.opts {{ display: grid; grid-template-columns: repeat(auto-fill, minmax(160px, 1fr)); gap: 18px 14px; }}
.opt {{ margin: 0; display: flex; flex-direction: column; gap: 8px; }}
.tile {{ width: 112px; height: 112px; }}
.ico {{ display: block; border-radius: 22.5%; }}
.mac {{ display: block; }}
figcaption {{ display: flex; flex-direction: column; gap: 2px; font-size: 13px; line-height: 18px; }}
figcaption span {{ color: var(--muted); }}
.homes {{ display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }}
@media (max-width: 640px) {{ .homes {{ grid-template-columns: 1fr; }} }}
.home {{ border-radius: 24px; padding: 22px 14px 18px; }}
.wall-dark {{ background: radial-gradient(60% 45% at 20% 15%, #7a5a44 0%, transparent 70%), radial-gradient(55% 40% at 90% 40%, #3a5a70 0%, transparent 72%), radial-gradient(60% 45% at 30% 85%, #2f4a3f 0%, transparent 70%), #15161b; }}
.wall-light {{ background: radial-gradient(60% 45% at 20% 15%, #f3d3bd 0%, transparent 70%), radial-gradient(55% 40% at 90% 40%, #c4dcec 0%, transparent 72%), radial-gradient(60% 45% at 30% 85%, #cfe5d6 0%, transparent 70%), #eef0f3; }}
.grid {{ display: grid; grid-template-columns: repeat(4, 1fr); gap: 16px 6px; justify-items: center; }}
.app {{ display: flex; flex-direction: column; align-items: center; gap: 5px; }}
.lbl-d {{ font-size: 11px; color: #fff; text-shadow: 0 1px 2px rgba(0,0,0,0.4); }}
.lbl-l {{ font-size: 11px; color: #1d1d1f; }}
.desk {{ border-radius: 18px; padding: 40px 16px 14px; display: flex; flex-direction: column; align-items: center; gap: 22px; }}
.dock {{ display: flex; gap: 8px; padding: 6px 10px; border-radius: 22px; background: rgba(255,255,255,0.18); -webkit-backdrop-filter: blur(20px); backdrop-filter: blur(20px); box-shadow: inset 0 0 0 1px rgba(255,255,255,0.22); }}
.wall-light .dock {{ background: rgba(255,255,255,0.45); }}
.dk {{ position: relative; }}
.dk.on::after {{ content: ""; position: absolute; left: 50%; bottom: -4px; width: 4px; height: 4px; margin-left: -2px; border-radius: 50%; background: rgba(255,255,255,0.8); }}
.sizes {{ display: flex; align-items: flex-end; gap: 18px; flex-wrap: wrap; }}
.sz {{ display: flex; flex-direction: column; align-items: center; gap: 4px; font-size: 11px; color: var(--muted); }}
.mbar {{ display: flex; align-items: center; gap: 16px; height: 28px; padding: 0 14px; border-radius: 10px; font-size: 13px; overflow: hidden; white-space: nowrap; }}
.mbar.light {{ background: rgba(246,246,246,0.85); color: #1d1d1f; }}
.mbar.dark {{ background: rgba(30,30,32,0.85); color: #f2f2f2; }}
.mbar + .mbar {{ margin-top: 8px; }}
.mbar .sp {{ flex: 1; }}
.mbar img {{ display: block; }}
.strip {{ position: relative; display: flex; flex-wrap: wrap; gap: 12px; padding: 14px 64px 14px 14px; border-radius: 16px; }}
.strip + .strip {{ margin-top: 6px; }}
.bgname {{ position: absolute; right: 14px; top: 50%; transform: translateY(-50%); font-size: 12px; font-weight: 600; }}
.tw {{ overflow-x: auto; }}
.ct {{ border-collapse: collapse; margin-top: 12px; font-size: 13px; width: 100%; min-width: 520px; }}
.ct th, .ct td {{ padding: 6px 8px; text-align: left; border-bottom: 1px solid rgba(255,255,255,0.1); font-variant-numeric: tabular-nums; }}
.ct td.ok {{ color: #6fcf97; }} .ct td.bad {{ color: #ff6b6b; font-weight: 700; }}
.ct tr.ref th, .ct tr.ref td {{ color: var(--muted); font-weight: 400; }}
</style></head><body><main>
<section><h1>Superdive icons</h1>
<p class="lead">One mark: a glass mouse pointer split down its spine into two planes, like a paper dart in a dive. The seam is what no system pointer has, so it survives in Dark, Tinted and the menu bar. Ink is the default.</p>
<div class="opts">{cards}</div></section>
<section><h2>On a wallpaper</h2><p class="lead">The family at real size on a dark and a light wallpaper.</p>
<div class="homes">{wall('wall-dark', 'lbl-d')}{wall('wall-light', 'lbl-l')}</div></section>
<section><h2>macOS</h2><p class="lead">AppIcon.icns from Ink on Apple's grid: an 824 tile in a 1024 canvas, radius 185, soft shadow. The 16 and 32 slots (shown here as they ship) use hand-tuned drawings: a bolder pointer, a lighter right plane, nudged right, with the tip on a pixel corner of the macOS tile so the left edge is one crisp column. To ship it, copy AppIcon.icns into the bundle's Contents/Resources.</p>
<div class="homes"><div class="desk wall-dark"><div class="dock">{dock}</div></div><div class="desk wall-light"><div class="dock">{dock}</div></div></div>
<div class="sizes" style="margin-top:16px">{sizes}</div></section>
<section><h2>Menu bar</h2><p class="lead">A template image (macOS colours it). Left: @2x with the seam. Right: @1x, solid and pixel-snapped.</p>
{menubar('light')}{menubar('dark')}</section>
<section><h2>Contrast check</h2><p class="lead">The pointer needs 4.5:1 against its tile; the tile edge needs 1.4:1 against each background (red if not). Tile L* is the tile's mean lightness with the pointer and its shadow masked out: Ink sits at {INK_L:.1f}, darker than Superscribe's Ink ({SS_L:.1f}) and Ink Glass ({SSG_L:.1f}) measured the same way. Measured from the rendered PNGs.</p>
{strips}<div class="tw"><table class="ct"><tr><th></th><th>Pointer vs tile</th><th>Edge vs black</th><th>vs dark</th><th>vs light</th><th>vs white</th><th>Tile L*</th></tr>{rows}</table></div></section>
</main></body></html>'''
open(os.path.join(OUT, 'preview.html'), 'w').write(page)

# ---- contact sheet ------------------------------------------------------------------------------
SHEET_ORDER = [k for k, _, _, _ in ICONS] + ['default-dark', 'default-tinted']
# Dark and Tinted are only the pointer: the system draws their tile, so the sheet shows them on one.
SYS_TILE = ('<linearGradient id="sys" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#3a3a3c"/><stop offset="1" stop-color="#1c1c1e"/></linearGradient>',
            '<rect width="1024" height="1024" rx="228" fill="url(#sys)"/><rect x="0.5" y="0.5" width="1023" height="1023" rx="227.5" fill="none" stroke="#fff" stroke-opacity="0.16" stroke-width="6"/>')
with tempfile.TemporaryDirectory() as tmp:
    tiles = []
    for key in SHEET_ORDER:
        big = small32 = small16 = os.path.join(OUT, f'{key}.png')
        if key == 'ink':
            small32, small16 = os.path.join(OUT, 'ink-32.png'), os.path.join(OUT, 'ink-16.png')
        if key.startswith('default-'):
            fill = '#f3eee9' if key == 'default-dark' else '#ffffff'
            src = os.path.join(tmp, f'{key}-sys.svg')
            open(src, 'w').write(svg(SYS_TILE[0], SYS_TILE[1] + two_planes(fill, fill)))
            big = small32 = small16 = os.path.join(tmp, f'{key}-sys.png')
            render(src, big, 1024)
        t = os.path.join(tmp, f'{key}.png')
        subprocess.run(['magick', '-size', '260x330', 'xc:#202024',
                        '(', big, '-resize', '220x220', ')', '-geometry', '+20+14', '-composite',
                        '(', small32, '-resize', '32x32', ')', '-geometry', '+20+248', '-composite',
                        '(', small16, '-resize', '16x16', ')', '-geometry', '+64+256', '-composite',
                        '(', small32, '-resize', '32x32', '-filter', 'point', '-resize', '64x64', ')', '-geometry', '+96+238', '-composite',
                        '-fill', '#ddd', '-pointsize', '15', '-annotate', '+176+290', key, t], check=True)
        tiles.append(t)
    mac = os.path.join(tmp, 'mac.png')
    subprocess.run(['magick', '-size', '260x330', 'xc:#202024', '(', os.path.join(MAC_DIR, 'AppIcon.png'), '-resize', '220x220', ')', '-geometry', '+20+14', '-composite',
                    '(', os.path.join(MB_DIR, 'MenuBarIcon@2x.png'), '-negate', '-filter', 'point', '-resize', '72x72', ')', '-geometry', '+20+246', '-composite',
                    '(', os.path.join(MB_DIR, 'MenuBarIcon.png'), '-negate', '-filter', 'point', '-resize', '72x72', ')', '-geometry', '+100+246', '-composite',
                    '-fill', '#ddd', '-pointsize', '15', '-annotate', '+182+290', 'macOS', mac], check=True)
    tiles.append(mac)
    rows_ = [tiles[i:i + 4] for i in range(0, len(tiles), 4)]
    row_files = []
    for i, r in enumerate(rows_):
        rf = os.path.join(tmp, f'row{i}.png')
        subprocess.run(['magick'] + r + ['+append', rf], check=True)
        row_files.append(rf)
    # No tIME chunk or date:create/date:modify text, so a re-run reproduces sheet.png byte for byte.
    subprocess.run(['magick'] + row_files + ['-background', '#202024', '-append', '+set', 'date:create', '+set', 'date:modify',
                                             '-define', 'png:exclude-chunks=date,time', os.path.join(OUT, 'sheet.png')], check=True)

print('written', len(ICONS), 'variants + dark/tinted, macOS icns, menu bar, preview, sheet to', OUT)
sys.exit(1 if fails else 0)
