#!/usr/bin/env python3
"""The arcade in front of the Asylum given real shape: the map's own faces (its arches cut in
six flat steps, a photo of a carved archway laid flat on its walls) remodelled one by one,
for the renderer to draw in place of each face in whatever draw holds it
(runtime/d3d9/prop_remodel.c, face remodels).

    python3 tools/brush_arches.py tools/props/asylum_arches.json [--game DIR] [--out DIR]

The recipe names the map, the brush models to look in (0 the world), a box round the
arcade and the walls' and the arches' undersides' materials:
    {"map": "maps/sm_hub_1.bsp", "models": [0, 55], "box": [[x0, y0, z0], [x1, y1, z1]],
     "wall": "PLASTER/ARCHA", "soffit": "PLASTER/OHCEILINGA"}
The arches are found from their undersides' steps (faces of the soffit material square to
a wall): each one's middle, spring, half span and rise, and the wall's two planes. Then:
- each arch's underside is one smooth curve through the steps' corners (an ellipse, the
  span a little wider than the rise), carried out past both faces of the wall to meet the
  mouldings;
- on the walls' faces, round each opening, the archivolt as the photo paints it: a narrow
  fascia, a groove, the broad roll, a groove, the outer fascia, a cove and a bead;
- the spandrel panels' frames as raised beads; the keystone's mask raised, with its chin
  and the scrolls beside it; the laurel either side of it as leaves;
- the cornice's mouldings, where the photo paints them, on the wall's faces and on the
  cornice's sloping front: the cap, beads, corona, roll, fascia, bead and cove.
All of it lies where the photo's carving is, the photo staying on it (each point takes the
picture of the flat face beneath it). The rings widen faster upward than sideways, as the
photo's do. Cut ends at a face's open edges (the wall's foot, the cornice's ends) are
closed with a strip down to the face.

Writes build/remodels/faces/<map>/<material, @ for />/<model>_<face>.msh and "keys" there
(as tools/brush_panels.py's: the first 16 hex digits of the SHA-1 of the face's corners,
each rounded to 1/16 unit as three int32, sorted), and build/props/brush/<map>/<name>.obj
and <name>_remodel.obj for review. Run tools/prop_pack.py after it.
"""
import argparse
import json
import math
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import brush_panels  # noqa: E402
import tex_extract  # noqa: E402

# --- the design, in the arch's own terms: u along the wall from its middle, v up from the
# spring line, h out of the face (map units) ---------------------------------------------

SEG = 30            # steps round half an arch
GROW = (14.5, 17.8)  # how much wider and taller the rings get from the opening to the panels'
OUT = 16.15         # line (t 0 to 1): the photo's distance from one to the other at mid height
EDGE = 1.6          # the archivolt's height at the opening, where the underside meets it
UNDER = -0.03       # where a part meets the flat face: just under it


def torus(s0, s1, h0, rise, n):
    return [(s0 + (s1 - s0) * k / n, h0 + rise * math.sin(math.pi * k / n)) for k in range(1, n)]


# out from the opening (s, at mid height) and height: read off the photo's rings (dark lines
# for its grooves at 2.5, 10.2, 15.3 out; the broad bright roll between 3 and 10)
ARCHIVOLT = ([(0.0, EDGE), (0.3, 1.78), (2.3, 1.78), (2.45, 1.48), (2.85, 1.48), (3.0, 1.62)]
             + torus(3.0, 10.0, 1.62, 0.98, 6)
             + [(10.0, 1.62), (10.2, 1.3), (10.5, 1.62), (10.7, 1.68), (14.45, 1.68), (14.65, 1.55),
                (14.8, 1.05), (15.05, 0.8), (15.25, 0.72), (15.4, 0.8), (15.65, 0.95), (15.9, 0.8), (16.05, 0.1),
                (OUT, UNDER)])

# the cornice, height above the spring line and out: from the photo's rows (its cap, the
# shadow under it, two beads, the corona, the roll under its shadow, the fascia, a bead, a cove)
CORNICE = ([(53.0, UNDER), (53.0, 2.45), (52.8, 2.6), (51.6, 2.6), (51.45, 2.4), (51.3, 1.8), (50.6, 1.8)]
           + [(50.6 - 0.4 * k / 4, 1.8 + 0.4 * math.sin(math.pi * k / 4)) for k in range(1, 4)]
           + [(50.2, 1.8), (50.05, 1.9)]
           + [(50.05 - 0.4 * k / 4, 1.9 + 0.3 * math.sin(math.pi * k / 4)) for k in range(1, 4)]
           + [(49.65, 1.9), (49.5, 2.0), (47.0, 2.0), (46.9, 1.95), (46.8, 0.95)]
           + torus(46.8, 44.1, 0.95, 0.75, 6)
           + [(44.1, 0.95), (43.95, 0.5), (43.45, 0.5), (43.3, 0.8), (37.9, 0.8), (37.75, 0.35), (37.4, 0.35)]
           + torus(37.4, 36.6, 0.35, 0.35, 4)
           + [(36.6, 0.35), (36.2, 0.3), (35.8, 0.22), (35.4, 0.12), (35.1, 0.04), (35.0, UNDER)])

PANEL = (-50.9, 48.4, 1.075)   # the field's side line (u), its top (v) and its curved side (t)
FRAME = (-55.4, 52.7, 11.6)    # the frame's outer line (u), its top (v) and its foot (v)
BEAD = 0.38                    # the frames' beads' radius
MASK = [((0.0, 55.3), (9.0, 8.8), 2.8), ((0.0, 45.6), (2.6, 2.4), 2.4)]  # head and chin: middle, half sizes, height
SCROLLS = ((9.0, 59.4), 1.1, 2.8)  # either side of the head: middle, radius, length
LAUREL = [(-8.4, 53.0), (-15.9, 50.2), (-22.1, 46.7), (-27.75, 43.2), (-29.6, 41.8)]  # the left spray's middle
LEAF = (3.0, 1.2, 0.75, 1.55)  # long, wide, high, apart


def ring(arch, t):
    return arch["a"] + GROW[0] * t, arch["b"] + GROW[1] * t


def ring_point(arch, t, th):
    a, b = ring(arch, t)
    return a * math.cos(th), b * math.sin(th)


def t_of(arch, u, v):
    """Which ring passes through (u, v)."""
    lo, hi = -2.0, 6.0
    for _ in range(40):
        t = (lo + hi) / 2
        a, b = ring(arch, t)
        if (u / a) ** 2 + (v / b) ** 2 > 1:
            lo = t
        else:
            hi = t
    return (lo + hi) / 2


def archivolt_h(s):
    pts = ARCHIVOLT
    if s <= 0:
        return pts[0][1]
    for (s0, h0), (s1, h1) in zip(pts, pts[1:]):
        if s <= s1:
            return h0 + (h1 - h0) * (s - s0) / max(s1 - s0, 1e-9)
    return 0.0


def surface_h(arch, u, v):
    t = t_of(arch, u, v)
    return archivolt_h(t * OUT) if 0 <= t <= 1 else 0.0


# Parts are triangles in (u, v, h), each wound anticlockwise seen from out of the face.

def area_uv(t):
    return (t[1][0] - t[0][0]) * (t[2][1] - t[0][1]) - (t[1][1] - t[0][1]) * (t[2][0] - t[0][0])


def up(tris):
    """A surface over the face (a grid, wound one way throughout) turned to face out of it."""
    s = sum(area_uv(t) for t in tris)
    return tris if s >= 0 else [(a, c, b) for a, b, c in tris]


def facing(tris, out):
    """Each triangle turned to face away from point `out(p)` gives for it (u, v, h)."""
    res = []
    for a, b, c in tris:
        a_, b_, c_ = map(np.array, (a, b, c))
        nn = np.cross(b_ - a_, c_ - a_)
        m = (a_ + b_ + c_) / 3
        res.append((a, b, c) if np.dot(nn, m - out(m)) >= 0 else (a, c, b))
    return res

def grid(rows):
    """Triangles between consecutive rows of (u, v, h) points (equal lengths)."""
    tris = []
    for r0, r1 in zip(rows, rows[1:]):
        for i in range(len(r0) - 1):
            tris.append((r0[i], r0[i + 1], r1[i + 1]))
            tris.append((r0[i], r1[i + 1], r1[i]))
    return tris


def archivolt(arch):
    ths = [math.pi * k / SEG for k in range(SEG + 1)]
    return up(grid([[(*ring_point(arch, s / OUT, th), h) for th in ths] for s, h in ARCHIVOLT]))


def cornice(arch, u0, u1):
    z0 = arch["z0"]
    return up(grid([[(u0, v - z0, h), (u1, v - z0, h)] for v, h in CORNICE]))


def bead(path, closed=False):
    """A half-round bead along a polyline of (u, v), mitred at its corners."""
    pts = [np.array(p, float) for p in path]
    if closed:
        pts = pts + [pts[0]]
    n = len(pts)
    offs = []
    for i in range(n):
        if closed and i in (0, n - 1):
            d0, d1 = pts[0] - pts[-2], pts[1] - pts[0]
        else:
            d0 = pts[i] - pts[i - 1] if i > 0 else pts[1] - pts[0]
            d1 = pts[i + 1] - pts[i] if i < n - 1 else d0
        d0, d1 = d0 / np.linalg.norm(d0), d1 / np.linalg.norm(d1)
        m = np.array([-(d0 + d1)[1], (d0 + d1)[0]])
        m /= np.linalg.norm(m)
        offs.append(m / max(np.dot(m, [-d1[1], d1[0]]), 0.3))
    prof = [(-BEAD, UNDER)] + [(-BEAD * math.cos(math.pi * k / 4), BEAD * math.sin(math.pi * k / 4)) for k in range(1, 4)] \
        + [(BEAD, UNDER)]
    rows = [[(*(pts[i] + offs[i] * w), h) for i in range(n)] for w, h in prof]
    return up(grid(rows))


def ellipse_arc(arch, t, th0, th1, step=math.radians(3)):
    n = max(2, int(abs(th1 - th0) / step) + 1)
    return [ring_point(arch, t, th0 + (th1 - th0) * k / n) for k in range(n + 1)]


def panels(arch):
    out = []
    for side in (1, -1):
        su, sv, st = PANEL
        a, b = ring(arch, st)
        thb = math.pi - math.asin(min(sv / b, 1))  # the top line meets the curve
        thc = math.pi - math.acos(min(-su / a, 1))  # the side line meets it
        field = [(su, sv)] + ellipse_arc(arch, st, thb, thc)
        fu, fv, ffoot = FRAME
        a1, b1 = ring(arch, 1.0)
        thd = math.pi - math.asin(min(fv / b1, 1))
        frame = [(fu, ffoot), (fu, fv), ring_point(arch, 1.0, thd)]
        for path, closed in ((field, True), (frame, False)):
            if side < 0:
                path = [(-p[0], p[1]) for p in path][::-1]
            out += bead(path, closed)
    return out


def dome(c, r, height, nr=6, na=14):
    """A raised boss: an ellipse in (u, v), rising steeply from under the surface and
    rounding over to a broad top at `height` (a carved mask's, not a ball's)."""
    rows = []
    for k in range(nr + 1):
        q = k / nr  # 0 the rim, 1 the top
        rad = math.cos(q * math.pi / 2) ** 0.6 if k < nr else 0.0
        h = -0.2 + (height + 0.2) * math.sin(q * math.pi / 2) ** 0.5
        rows.append([(c[0] + r[0] * rad * math.cos(2 * math.pi * j / na), c[1] + r[1] * rad * math.sin(2 * math.pi * j / na), h)
                     for j in range(na + 1)])
    return up(grid(rows))


def scroll(cu, cv, radius, length, n=8):
    """A rolled scroll: a short round bar along u, half sunk, its ends closed."""
    rings = []
    for e in (-1, 1):
        u = cu + e * length / 2
        rings.append([(u, cv + radius * math.cos(2 * math.pi * k / n), 1.4 + radius * math.sin(2 * math.pi * k / n))
                      for k in range(n + 1)])
    tris = facing(grid(rings), lambda m: np.array([m[0], cv, 1.4]))
    for e, rg in zip((-1, 1), rings):
        mid = (cu + e * length / 2, cv, 1.4)
        tris += facing([(mid, p, q) for p, q in zip(rg, rg[1:])], lambda m, e=e: m - np.array([e, 0, 0]))
    return tris


def leaves(arch, path):
    """Laurel leaves along a spray, alternating side and tilt, each with a raised midrib."""
    L, W, H, gap = LEAF
    pts = [np.array(p, float) for p in path]
    seg = [np.linalg.norm(q - p) for p, q in zip(pts, pts[1:])]
    total, tris, k = sum(seg), [], 0
    d = gap / 2
    while d < total - gap / 2:
        i, rest = 0, d
        while rest > seg[i]:
            rest -= seg[i]
            i += 1
        tang = (pts[i + 1] - pts[i]) / seg[i]
        side = 1 if k % 2 else -1
        perp = np.array([-tang[1], tang[0]])
        ang = math.radians(28) * side
        dirv = tang * math.cos(ang) + perp * math.sin(ang)
        pv = np.array([-dirv[1], dirv[0]])
        c = pts[i] + tang * rest + perp * side * 0.55
        base = surface_h(arch, *c) - 0.2
        st = [-1, -0.5, 0, 0.5, 1]
        left = [(*(c + dirv * s * L / 2 + pv * W / 2 * math.sqrt(1 - s * s)), base) for s in st]
        right = [(*(c + dirv * s * L / 2 - pv * W / 2 * math.sqrt(1 - s * s)), base) for s in st]
        mid = [(*(c + dirv * s * L / 2), base + (0.1 if abs(s) == 1 else H * math.sqrt(1 - s * s * 0.8))) for s in st]
        tris += up(grid([left, mid, right]))
        d += gap
        k += 1
    return tris


def wall_parts(arch):
    parts = archivolt(arch) + panels(arch)
    for c, r, h in MASK:
        parts += dome(c, r, h)
    (su, sv), rad, ln = SCROLLS
    parts += scroll(su, sv, rad, ln) + scroll(-su, sv, rad, ln)
    parts += leaves(arch, LAUREL) + leaves(arch, [(-u, v) for u, v in LAUREL])
    return parts


# --- faces --------------------------------------------------------------------------------

def normal_of(f):
    """The way a face faces (the game winds them clockwise seen from in front), from all its
    corners (Newell's), as some faces start with three in a line."""
    c = np.asarray(f["corners"], float)
    d = np.roll(c, -1, axis=0)
    n = -np.array([np.sum((c[:, 1] - d[:, 1]) * (c[:, 2] + d[:, 2])), np.sum((c[:, 2] - d[:, 2]) * (c[:, 0] + d[:, 0])),
                   np.sum((c[:, 0] - d[:, 0]) * (c[:, 1] + d[:, 1]))])
    return n / np.linalg.norm(n)


def find_arches(steps):
    groups = {}
    for key, f in steps:
        n = normal_of(f)
        thick = 1 if abs(n[1]) < 1e-3 else 0  # the axis through the wall
        c = f["corners"]
        groups.setdefault((thick, round(c[:, thick].min(), 1), round(c[:, thick].max(), 1)), []).append((key, f))
    arches = []
    for (thick, lo, hi), fs in sorted(groups.items()):
        along = 1 - thick
        fs.sort(key=lambda kf: kf[1]["corners"][:, along].min())
        runs, cur, end = [], [], -math.inf
        for kf in fs:  # one wall holds several arches: split where the steps leave a gap
            a0, a1 = kf[1]["corners"][:, along].min(), kf[1]["corners"][:, along].max()
            if cur and a0 > end + 0.5:
                runs.append(cur)
                cur, end = [], -math.inf
            cur.append(kf)
            end = max(end, a1)
        runs.append(cur)
        for run in runs:
            pts = np.concatenate([f["corners"] for _, f in run])
            a0, a1 = pts[:, along].min(), pts[:, along].max()
            arches.append({"along": along, "thick": thick, "centre": (a0 + a1) / 2, "z0": pts[:, 2].min(),
                           "a": (a1 - a0) / 2, "b": pts[:, 2].max() - pts[:, 2].min(), "planes": (lo, hi),
                           "steps": {k for k, _ in run}})
    return arches


class Frame:
    """A face's plane in an arch's terms: (u, v, h) to the map's points and back."""

    def __init__(self, face, arch):
        self.f, self.arch = face, arch
        self.n = normal_of(face)
        c = face["corners"]
        self.d = float(self.n @ c[0])
        self.al, self.th = arch["along"], arch["thick"]

    def point(self, u, v, h=0.0):
        p = np.zeros(3)
        p[self.al] = self.arch["centre"] + u
        p[2] = self.arch["z0"] + v
        p[self.th] = (self.d - self.n[self.al] * p[self.al] - self.n[2] * p[2]) / self.n[self.th]
        return p + self.n * h

    def uv2(self, p):
        return np.array([p[self.al] - self.arch["centre"], p[2] - self.arch["z0"]])


def clip(poly, a, b, c):
    """The part of a polygon (list of (u, v, h)) where a u + b v <= c."""
    out = []
    for i in range(len(poly)):
        p, q = poly[i], poly[(i + 1) % len(poly)]
        dp, dq = a * p[0] + b * p[1] - c, a * q[0] + b * q[1] - c
        if dp <= 0:
            out.append(p)
        if (dp < 0 < dq) or (dq < 0 < dp):
            s = dp / (dp - dq)
            out.append(tuple(p[k] + (q[k] - p[k]) * s for k in range(3)))
    return out


def ear_clip(pts):
    """Triangles of a simple polygon (list of 2D points, either winding)."""
    idx = list(range(len(pts)))
    area = sum(pts[i][0] * pts[(i + 1) % len(pts)][1] - pts[(i + 1) % len(pts)][0] * pts[i][1] for i in idx)
    if area < 0:
        idx.reverse()
    tris = []
    guard = 0
    while len(idx) > 3 and guard < 10000:
        guard += 1
        for k in range(len(idx)):
            i0, i1, i2 = idx[k - 1], idx[k], idx[(k + 1) % len(idx)]
            a, b, c = pts[i0], pts[i1], pts[i2]
            cr = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
            if cr <= 1e-12:
                continue
            inside = False
            for j in idx:
                if j in (i0, i1, i2):
                    continue
                p = pts[j]
                d1 = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0])
                d2 = (c[0] - b[0]) * (p[1] - b[1]) - (c[1] - b[1]) * (p[0] - b[0])
                d3 = (a[0] - c[0]) * (p[1] - c[1]) - (a[1] - c[1]) * (p[0] - c[0])
                if d1 > 1e-12 and d2 > 1e-12 and d3 > 1e-12:
                    inside = True
                    break
            if not inside:
                tris.append((i0, i1, i2))
                idx.pop(k)
                break
        else:
            break
    if len(idx) == 3:
        tris.append(tuple(idx))
    return tris


def shared_edges(faces):
    """For each face, which of its edges another face in its plane shares (by key, edge)."""
    out = {}
    for f in faces:
        n, c = np.array(f["normal"]), np.array(f["corners"])
        d = n @ c[0]
        flags = []
        for i in range(len(c)):
            p, q = c[i], c[(i + 1) % len(c)]
            mid = (p + q) / 2
            hit = False
            for g in faces:
                if g is f or np.dot(g["normal"], n) < 0.999 or abs(np.dot(n, g["corners"][0]) - d) > 0.01:
                    continue
                gc = np.array(g["corners"])
                for j in range(len(gc)):
                    a, b = gc[j], gc[(j + 1) % len(gc)]
                    ab = b - a
                    s = np.dot(mid - a, ab) / np.dot(ab, ab)
                    if 0 < s < 1 and np.linalg.norm(a + ab * s - mid) < 0.01:
                        hit = True
                        break
                if hit:
                    break
            flags.append(hit)
        out[f["key"]] = flags
    return out


def wall_remodel(face, fr_arches, shared):
    """Triangles (3 map points each, with the face they lie on) of a wall face remodelled."""
    c = np.array(face["corners"])
    n = normal_of(face)
    tris = []
    # the flat face, its edges along the opening bent to the arch's curve
    fr0 = fr_arches[0][0]
    uv = [fr0.uv2(p) for p in c]
    arch = fr0.arch
    ring_ts = [t_of(arch, *q) for q in uv]
    poly, opening = [], []
    for i in range(len(c)):
        j = (i + 1) % len(c)
        if abs(ring_ts[i]) < 0.1 and uv[i][1] > -0.01:  # a step's corner, a little inside the curve: onto it
            poly.append(ring_point(arch, 0, math.atan2(uv[i][1] / arch["b"], uv[i][0] / arch["a"])))
        else:
            poly.append(tuple(uv[i]))
        on = abs(ring_ts[i]) < 0.1 and abs(ring_ts[j]) < 0.1 and uv[i][1] > -0.01 and uv[j][1] > -0.01
        opening.append(on)
        if on:
            th0 = math.atan2(uv[i][1] / arch["b"], uv[i][0] / arch["a"])
            th1 = math.atan2(uv[j][1] / arch["b"], uv[j][0] / arch["a"])
            between = [math.pi * k / SEG for k in range(SEG + 1)
                       if min(th0, th1) + 1e-6 < math.pi * k / SEG < max(th0, th1) - 1e-6]
            poly += [ring_point(arch, 0, th) for th in (between if th0 < th1 else between[::-1])]
    hand = np.dot(np.cross(fr0.point(1, 0) - fr0.point(0, 0), fr0.point(0, 1) - fr0.point(0, 0)), n) > 0

    def emit(fr, a, b, c):  # anticlockwise in (u, v, h): anticlockwise in the map seen from out of the face
        pa, pb, pc = fr.point(*a), fr.point(*b), fr.point(*c)
        tris.append((pa, pb, pc) if hand else (pa, pc, pb))

    for a, b, cc in ear_clip(poly):
        emit(fr0, (*poly[a], 0.0), (*poly[b], 0.0), (*poly[cc], 0.0))
    flat = len(tris)
    # the face's sides as half-planes a u + b v <= c (inside): the opening's chords moved
    # out past the curve, so the parts between them and it are kept
    area = sum(uv[i][0] * uv[(i + 1) % len(uv)][1] - uv[(i + 1) % len(uv)][0] * uv[i][1] for i in range(len(uv)))
    sides = []
    for i in range(len(uv)):
        p, q = uv[i], uv[(i + 1) % len(uv)]
        e = q - p
        out_n = np.array([e[1], -e[0]]) if area > 0 else np.array([-e[1], e[0]])
        out_n /= np.linalg.norm(out_n)
        cval = out_n @ p + (2.0 if opening[i] else 0.0)  # past the curve's bulge (1.3 at most)
        sides.append((out_n, cval, opening[i] or shared[i]))
    for fr, parts in fr_arches:
        for tri in parts:
            poly3 = list(tri)
            for out_n, cval, _ in sides:
                poly3 = clip(poly3, out_n[0], out_n[1], cval)
                if len(poly3) < 3:
                    break
            for k in range(1, len(poly3) - 1):
                emit(fr, poly3[0], poly3[k], poly3[k + 1])
            # cut ends at an open edge closed down to the face
            for out_n, cval, skip in sides:
                if skip:
                    continue
                on = [q for q in poly3 if abs(out_n[0] * q[0] + out_n[1] * q[1] - cval) < 1e-6]
                if len(on) == 2 and max(on[0][2], on[1][2]) > 0.01:
                    p0, p1 = on
                    q0, q1 = (p0[0], p0[1], UNDER), (p1[0], p1[1], UNDER)
                    out3 = np.array([out_n[0], out_n[1], 0.0])
                    for t in facing([(p0, p1, q1), (p0, q1, q0)], lambda m, o=out3: m - o):
                        emit(fr, *t)
    return tris, flat


def soffit_remodel(face, arch, reach):
    """The step replaced by its share of the arch's curve, carried past the wall's faces."""
    c = np.array(face["corners"])
    al, th_ax = arch["along"], arch["thick"]
    ths = sorted({round(math.atan2((p[2] - arch["z0"]) / arch["b"], (p[al] - arch["centre"]) / arch["a"]), 6) for p in c})
    # its ends taken to the nearest of the archivolt's steps, so the two meet point for point
    k0, k1 = (round(min(max(th, 0.0), math.pi) / (math.pi / SEG)) for th in (ths[0], ths[-1]))
    grid_ths = [math.pi * k / SEG for k in range(k0, k1 + 1)]
    lo, hi = arch["planes"][0] - reach, arch["planes"][1] + reach
    tris = []
    for a0, a1 in zip(grid_ths, grid_ths[1:]):
        quad = []
        for th, w in ((a0, lo), (a1, lo), (a1, hi), (a0, hi)):
            p = np.zeros(3)
            p[al] = arch["centre"] + arch["a"] * math.cos(th)
            p[2] = arch["z0"] + arch["b"] * math.sin(th)
            p[th_ax] = w
            quad.append(p)
        tris += [(quad[0], quad[1], quad[2]), (quad[0], quad[2], quad[3])]

    def axis(m):  # faces into the opening: away from the point beyond the curve
        p = np.array(m)
        p[al] = arch["centre"] + 2 * (p[al] - arch["centre"])
        p[2] = arch["z0"] + 2 * (p[2] - arch["z0"])
        return p
    return facing(tris, axis)


def finish(tris, face, smooth=40, normal=None):
    """Vertices (position, normal, UV) and triangles, wound as the game winds (clockwise from
    in front), normals smoothed across edges under `smooth` degrees, or `normal(p)`'s."""
    n_face = normal_of(face)
    pts = []
    fn = []
    for a, b, c in tris:
        a, b, c = map(np.asarray, (a, b, c))
        nn = np.cross(b - a, c - a)
        ln = np.linalg.norm(nn)
        if ln < 1e-9:
            continue
        nn /= ln
        pts.append((a, b, c))
        fn.append((nn, ln))
    cos_s = math.cos(math.radians(smooth))
    out_tris, out_n = pts, fn
    by_pos = {}
    for ti, tri in enumerate(out_tris):
        for p in tri:
            by_pos.setdefault(tuple(np.round(p, 4)), []).append(ti)
    verts, idx, ids = [], [], {}
    for ti, tri in enumerate(out_tris):
        nn = out_n[ti][0]
        tri_idx = []
        for p in tri:
            acc = np.zeros(3)
            for tj in by_pos[tuple(np.round(p, 4))]:
                if np.dot(out_n[tj][0], nn) >= cos_s:
                    acc += out_n[tj][0] * out_n[tj][1]
            vn = acc / np.linalg.norm(acc) if normal is None else normal(p)
            q = p - n_face * np.dot(p - np.array(face["corners"][0]), n_face)  # the picture of the face beneath
            u, v = brush_panels.uv(face, q)
            vert = [*p, *vn, u, v]
            k = tuple(round(x, 4) for x in vert)
            if k not in ids:
                ids[k] = len(verts)
                verts.append(vert)
            tri_idx.append(ids[k])
        # the game's winding: clockwise seen from where it faces
        idx.append((tri_idx[0], tri_idx[2], tri_idx[1]))
    return verts, idx


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("recipe")
    ap.add_argument("--game", default=os.path.abspath(os.path.join(HERE, "..", "..")))
    ap.add_argument("--out", default=os.path.join(HERE, "..", "build"))
    args = ap.parse_args()
    rc = json.load(open(args.recipe))
    data = tex_extract.read(args.game, tex_extract.vpk_index(args.game), rc["map"])
    if not data:
        sys.exit(f"{rc['map']}: not found")
    models = brush_panels.read_bsp(data)
    box = np.array(rc["box"], float)
    mapname = os.path.splitext(os.path.basename(rc["map"]))[0]
    name = os.path.splitext(os.path.basename(args.recipe))[0]

    picked = []
    for m in rc["models"]:
        for i, f in enumerate(models[m]):
            mid = f["corners"].mean(0)
            if np.all(mid >= box[0]) and np.all(mid <= box[1]):
                f = dict(f, key=f"{m}_{i}", model=m, index=i)
                f["normal"] = normal_of(f).tolist()
                picked.append(f)
    soffit, wall = rc["soffit"].lower(), rc["wall"].lower()
    steps = [(f["key"], f) for f in picked if f["material"].lower() == soffit and abs(f["normal"][2]) < 0.999
             and min(abs(f["normal"][0]), abs(f["normal"][1])) < 1e-3]
    arches = find_arches(steps)
    for k, a in enumerate(arches):
        print(f"arch {k}: along {'xy'[a['along']]} {a['centre']:.1f}, spring {a['z0']:.1f}, span {2 * a['a']:.1f}, "
              f"rise {a['b']:.1f}, wall {a['planes'][0]:.1f} to {a['planes'][1]:.1f}, {len(a['steps'])} steps")

    # the faces each arch reaches: walls in its planes, the cornice's front above
    jobs = []
    for f in picked:
        n, c = np.array(f["normal"]), f["corners"]
        if f["material"].lower() == soffit:
            a = next((a for a in arches if f["key"] in a["steps"]), None)
            if a:
                jobs.append((f, "step", [a]))
            continue
        if f["material"].lower() != wall:
            continue
        mine = []
        for a in arches:
            t, al = a["thick"], a["along"]
            lo_a, hi_a = c[:, al].min() - a["centre"], c[:, al].max() - a["centre"]
            if hi_a < -64 or lo_a > 64:
                continue
            in_plane = abs(abs(n[t]) - 1) < 1e-3 and min(abs(c[0, t] - p) for p in a["planes"]) < 0.05
            front = 0.9 < abs(n[t]) < 0.999 and n[2] < 0 and c[:, 2].min() >= a["z0"] + a["b"] + 15 \
                and min(abs(c[:, t].mean() - p) for p in a["planes"]) < 20
            if in_plane:
                mine.append((a, "wall"))
            elif front:
                mine.append((a, "cornice"))
        if mine:
            jobs.append((f, mine[0][1], [a for a, _ in mine]))
    walls = [f for f, role, _ in jobs if role != "step"]
    shared = shared_edges(walls)

    rdir = os.path.join(args.out, "remodels", "faces", mapname)
    pdir = os.path.join(args.out, "props", "brush", mapname)
    os.makedirs(rdir, exist_ok=True)
    os.makedirs(pdir, exist_ok=True)
    lines, review, total_old, total_new = [], [], 0, 0
    counts = {}
    for f, role, arcs in jobs:
        if role == "step":
            # a little past the archivolt's edge, under its rounded arris: no hairline between
            tris = soffit_remodel(f, arcs[0], EDGE + 0.15)
            a = arcs[0]

            def curve_normal(p, a=a):  # the curve's own, into the opening
                q = np.zeros(3)
                q[a["along"]] = -(p[a["along"]] - a["centre"]) / a["a"] ** 2
                q[2] = -(p[2] - a["z0"]) / a["b"] ** 2
                return q / np.linalg.norm(q)
            flat = 0
        else:
            curve_normal = None
            fr_parts = []
            for a in arcs:
                fr = Frame(f, a)
                lo_a = f["corners"][:, a["along"]].min() - a["centre"]
                hi_a = f["corners"][:, a["along"]].max() - a["centre"]
                parts = cornice(a, max(-64, lo_a - 1), min(64, hi_a + 1))
                if role == "wall":
                    parts = parts + wall_parts(a)
                else:
                    for cc, r, h in MASK:
                        parts += dome(cc, r, h)
                    (su, sv), rad, ln = SCROLLS
                    parts += scroll(su, sv, rad, ln) + scroll(-su, sv, rad, ln)
                fr_parts.append((fr, parts))
            tris, flat = wall_remodel(f, fr_parts, shared[f["key"]])
            if len(tris) == flat and flat == len(f["corners"]) - 2:
                continue  # nothing of the carving reaches it
        verts, idx = finish(tris, f, normal=curve_normal)
        mat = f["material"].lower().replace("/", "@")
        rel = f"faces/{mapname}/{mat}/{f['key']}.msh"
        os.makedirs(os.path.join(args.out, "remodels", os.path.dirname(rel)), exist_ok=True)
        blob = [b"BLPM", np.array([len(verts), len(idx), 0], "<u4").tobytes(),
                np.array(verts, "<f4").tobytes(), np.array(idx, "<u4").tobytes()]
        brush_panels.write_file(os.path.join(args.out, "remodels", rel), b"".join(blob))
        nold = len(f["corners"]) - 2
        lines.append(f"{brush_panels.pos_key(f['corners'])} {nold} {rel}\n")
        review.append((f, verts, idx))
        total_old += nold
        total_new += len(idx)
        counts[role] = counts.get(role, 0) + 1
    brush_panels.write_file(os.path.join(rdir, "keys"), "".join(lines))

    # for review: the faces as they were and as remodelled, with their pictures
    def write_obj(path, items):
        with open(path, "w") as o:
            o.write(f"mtllib {name}.mtl\n")
            vn = 0
            for f, verts, idx in items:
                o.write(f"usemtl {f['material'].lower().replace('/', '_')}\n")
                for v in verts:
                    o.write(f"v {v[0]:.4f} {v[1]:.4f} {v[2]:.4f}\nvn {v[3]:.4f} {v[4]:.4f} {v[5]:.4f}\nvt {v[6]:.5f} {1 - v[7]:.5f}\n")
                for t in idx:  # the game's clockwise winding; OBJ readers want it the other way
                    o.write("f " + " ".join(f"{vn + k + 1}/{vn + k + 1}/{vn + k + 1}" for k in (t[0], t[2], t[1])) + "\n")
                vn += len(verts)

    orig = []
    for f, _, _ in review:
        c = f["corners"]
        n = f["normal"]
        verts = [[*p, *n, *brush_panels.uv(f, p)] for p in c]
        idx = [(0, k, k + 1) for k in range(1, len(c) - 1)]
        orig.append((f, verts, idx))
    write_obj(os.path.join(pdir, name + ".obj"), orig)
    write_obj(os.path.join(pdir, name + "_remodel.obj"), review)
    with open(os.path.join(pdir, name + ".mtl"), "w") as o:
        for mat in sorted({f["material"].lower() for f, _, _ in review}):
            png = os.path.join(args.out, "textures", "maps", mapname, mat + ".png")
            o.write(f"newmtl {mat.replace('/', '_')}\nmap_Kd {png}\n\n")
    print(f"{len(lines)} faces remodelled ({counts}): {total_old} triangles drawn as {total_new}")
    print(f"listed in {os.path.join(rdir, 'keys')}; run tools/prop_pack.py to rebuild the index")


if __name__ == "__main__":
    main()
