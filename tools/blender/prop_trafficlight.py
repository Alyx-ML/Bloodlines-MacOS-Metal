"""Build the traffic-light post with its street lamp (models/scenery/street/streetlight/streetlight)
anew: the pole round and tapering, capped; the cast base turned with twelve real flutes where the
picture paints them and a beaded shoulder; the collar with five real grooves on its painted
lines; the mast arm and the lamp's swan-neck arm smooth round tubes through the original's
sections, the lamp arm strapped to the pole; the lamp's head a rounded shell with its lens a
shallow bowl under it; each signal lamp a round can, a door ring, a domed lens and a visor with
a real wall and a rolled lip, cut on the slant as the original's; the back boxes and plates with
eased edges; the walk sign's hood a real frame; the brackets round pipes with bent elbows, held
by clamp blocks strapped to the pole; the hanger at the arm's end round, its rod with a nut; the
cross bar with eased edges (the original is six- and eight-sided throughout, its flutes and
grooves only painted).

    Blender --background --python tools/blender/prop_trafficlight.py -- tools/props/streetlight.json

Recipe: {"model": "models/scenery/street/streetlight/streetlight.mdl", "method": "build"}

Measured from the original (angles from +x toward +y, a the share of a turn from the seam):
  pole    r 5.45 to z 191.27, then to 3.95 at 328.94; u -1.992 + 0.438 a from -135 degrees,
          v 0.332 + 0.014205 (z - 42.11)
  base    r 13.51 at 0 to 11.09 at 38.08, in to 5.45 at 42.11; u -1.162 + 2 a from -135,
          v 1.002 + 0.941 z / 38.08; the picture's flutes at 0.105, 0.27, 0.449, 0.625, 0.793,
          0.957 of each tile, from z 4 to 36.5
  collar  r 8.71 from 162.3 to 188.64 on chamfers from the pole; u along it 2.332, 2.505, 3.329,
          3.502 at its corners, v 3.197 + 0.639 of a turn back from +y
  mast    through (0, -0.07, 179.2) r 4.95, (-0.23, -39.22, 209.48) r 3.84, (0, -90.4, 231.6)
          r 3.15, (0, -138.07, 234.9) r 2.3; u 2.444 - 0.416 a from -x by the bottom, v -0.345,
          0.082, 0.845, 1.62 at those sections
  lamp arm through seven sections from (0.39, -7.25, 264.52) r 2.95 to (0.39, -74.99, 322.56)
          r 1.1; u 0.739 - 0.0403 (x - 0.39), v 0.013 to 0.825 at them
  signals each lens r 4.79 facing +x, u -1.493 + 0.1043 dy, v 2.499 + 0.1065 dz; its door ring
          r 5.64, 1.9 deep, 0.84 behind it; its visor r 5.22 outside, 4.79 in, cut from 1.29 in
          front at the bottom to 7.46 at the top; u 0.066 + a from the bottom toward -y, v down
          0.06 a unit toward the front
"""
import math
import os
import sys

import bmesh
import bpy
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
POLE, BASE, GRAF, HOODS, LENS, PED = "pole_green", "pole_green_base", "streetlightgraffiti", "streetlighthoods", "lens", "pedlight"
X, Y, Z = Vector((1, 0, 0)), Vector((0, 1, 0)), Vector((0, 0, 1))


# --- building blocks ----------------------------------------------------------------------
def grid(bm, rows, uvs):
    """Quads between rows of points, each row a loop given with its first point again at the end."""
    layer = bm.loops.layers.uv.verify()
    vs = [[bm.verts.new(p) for p in row] for row in rows]
    for i in range(len(rows) - 1):
        for j in range(len(rows[i]) - 1):
            ids = [(i, j), (i, j + 1), (i + 1, j + 1), (i + 1, j)]
            if (rows[i][j] - rows[i][j + 1]).length < 1e-6:
                ids.pop(1)
            elif (rows[i + 1][j] - rows[i + 1][j + 1]).length < 1e-6:
                ids.pop(3)
            f = bm.faces.new([vs[a][b] for a, b in ids])
            for loop, (a, b) in zip(f.loops, ids):
                loop[layer].uv = uvs[a][b]


def piece(bm, label, mat, planes=None, outward_from=None):
    """A finished part: points welded, faces turned outward (a closed piece by its volume, an
    open band away from the axis through outward_from), its UVs from planes if given."""
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=1e-4)
    if outward_from is None:
        bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    else:
        a, d = outward_from
        bm.normal_update()
        for f in bm.faces:
            c = f.calc_center_median() - a
            if f.normal.dot(c - d * c.dot(d)) < 0:
                f.normal_flip()
    bm.loops.layers.uv.verify()
    ob = kit.mesh(bm, label, mat)
    if planes is not None:
        kit.plane_uvs(ob, planes=planes)
    return ob


def own_planes(mat, keep):
    """The original's faces of one part (all corners pass keep), every one usable."""
    planes = kit.Planes(mat, only=lambda pts, uvs: all(keep(p) for p in pts))
    planes.tris = [(pts, uvs, n, True) for pts, uvs, n, _ in planes.tris]
    return planes


def inside(lo, hi, pad=0.06):
    return lambda p: all(lo[k] - pad <= p[k] <= hi[k] + pad for k in range(3))


def loft(bm, sections, cap=True):
    """Faces through closed outlines of 3D points (each a list of the same length)."""
    rings = [[bm.verts.new(p) for p in s] for s in sections]
    for a, b in zip(rings, rings[1:]):
        n = len(a)
        for k in range(n):
            m = (k + 1) % n
            bm.faces.new((a[k], a[m], b[m], b[k]))
    if cap:
        bm.faces.new(rings[0])
        bm.faces.new(rings[-1])


def rounded(poly, radii, seg=3):
    """A 2D polygon with each corner rounded, always seg + 1 points a corner."""
    pts = []
    n = len(poly)
    for k in range(n):
        p, a, b = Vector(poly[k]), Vector(poly[k - 1]), Vector(poly[(k + 1) % n])
        r = max(radii[k], 0.02)
        p1 = p + (a - p).normalized() * min(r, (a - p).length * 0.45)
        p2 = p + (b - p).normalized() * min(r, (b - p).length * 0.45)
        for t in range(seg + 1):
            t /= seg
            pts.append((1 - t) ** 2 * p1 + 2 * (1 - t) * t * p + t * t * p2)
    return pts


def rrect(c0, c1, r, d=0.0, seg=3):
    """A rectangle (corners c0, c1 in 2D) set in by d, its corners rounded r - d."""
    (a0, b0), (a1, b1) = c0, c1
    poly = [(a1 - d, b0 + d), (a1 - d, b1 - d), (a0 + d, b1 - d), (a0 + d, b0 + d)]
    return rounded(poly, [r - d] * 4, seg)


def block(bm, axis, lo, hi, r, ease, seg=3):
    """A box from lo to hi with its edges along axis rounded r and its ends' edges eased."""
    k = "xyz".index(axis)
    o = [i for i in range(3) if i != k]

    def at(t, d):
        pts = rrect((lo[o[0]], lo[o[1]]), (hi[o[0]], hi[o[1]]), r, d, seg)
        out = []
        for p in pts:
            q = [0.0, 0.0, 0.0]
            q[k], q[o[0]], q[o[1]] = t, p.x, p.y
            out.append(Vector(q))
        return out
    loft(bm, [at(lo[k], ease), at(lo[k] + ease, 0.0), at(hi[k] - ease, 0.0), at(hi[k], ease)])


def frustum(bm, back, front, r, ease):
    """A box along x from back (x, y0, y1, z0, z1) to front, its edges rounded, ends eased."""
    def at(f, d):
        x = back[0] + (front[0] - back[0]) * f
        y0, y1, z0, z1 = (back[i] + (front[i] - back[i]) * f for i in (1, 2, 3, 4))
        return [Vector((x, p.x, p.y)) for p in rrect((y0, z0), (y1, z1), r, d)]
    e = ease / (front[0] - back[0])
    loft(bm, [at(0.0, ease), at(e, 0.0), at(1 - e, 0.0), at(1.0, ease)])


def lathe_rows(prof, sides, centre, axis, side0, uv, a_cols=None):
    """Rows of points turned about axis through centre from (r, h) points; side0 the direction
    of the seam (a = 0), a turning toward axis x side0. uv(a, k) for profile point k."""
    side1 = axis.cross(side0)
    cols = a_cols or [j / sides for j in range(sides + 1)]
    rows = [[centre + axis * h + r * (math.cos(2 * math.pi * a) * side0 + math.sin(2 * math.pi * a) * side1)
             for a in cols] for r, h in prof]
    uvs = [[uv(a, k) for a in cols] for k in range(len(prof))]
    return rows, uvs


def catmull(pts, per):
    """Samples of a Catmull-Rom curve through pts: (point, span, t), per samples a span."""
    p = [pts[0] * 2 - pts[1]] + list(pts) + [pts[-1] * 2 - pts[-2]]
    out = []
    for i in range(1, len(p) - 2):
        for k in range(per):
            t = k / per
            a, b, c, d = p[i - 1], p[i], p[i + 1], p[i + 2]
            out.append((0.5 * ((2 * b) + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t * t
                               + (-a + 3 * b - 3 * c + d) * t ** 3), i - 1, t))
    return out + [(pts[-1], len(pts) - 2, 1.0)]


def fillet(pts, r, seg=4):
    """A polyline with its corners turned through arcs of about r."""
    out = [pts[0]]
    for k in range(1, len(pts) - 1):
        a, p, b = pts[k - 1], pts[k], pts[k + 1]
        p1 = p + (a - p).normalized() * min(r, (a - p).length * 0.45)
        p2 = p + (b - p).normalized() * min(r, (b - p).length * 0.45)
        out += [(1 - t) ** 2 * p1 + 2 * (1 - t) * t * p + t * t * p2 for t in (j / seg for j in range(seg + 1))]
    return out + [pts[-1]]


def frames(line, n0):
    """Frames along a line, turned with it as little as can be (n0 the first one's normal)."""
    ts = []
    for i in range(len(line)):
        t = line[min(i + 1, len(line) - 1)] - line[max(i - 1, 0)]
        ts.append(t.normalized())
    n = (n0 - ts[0] * n0.dot(ts[0])).normalized()
    out = [(ts[0], n)]
    for i in range(1, len(line)):
        n = ts[i - 1].rotation_difference(ts[i]) @ n
        n = (n - ts[i] * n.dot(ts[i])).normalized()
        out.append((ts[i], n))
    return out


def sweep(line, radius, uv, sides, n0, caps=(0.6, 0.6)):
    """Rows of a round tube along line; radius(i), uv(i, a, point). Each end closed by a shallow
    dome caps[k] deep (0 for flat)."""
    fr = frames(line, n0)
    cols = [j / sides for j in range(sides + 1)]
    rows, uvs = [], []

    def ring(c, t, n, r):
        b = t.cross(n)
        return [c + r * (math.cos(2 * math.pi * a) * n + math.sin(2 * math.pi * a) * b) for a in cols]
    t0, n0_ = fr[0]
    r0 = radius(0)
    for f, back in ((0.0, caps[0]), (0.75, caps[0] * 0.55)):
        row = ring(line[0] - t0 * back, t0, n0_, r0 * f)
        rows.append(row)
        uvs.append([uv(0, a, p) for a, p in zip(cols, row)])
    for i, c in enumerate(line):
        t, n = fr[i]
        row = ring(c, t, n, radius(i))
        rows.append(row)
        uvs.append([uv(i, a, p) for a, p in zip(cols, row)])
    t1, n1 = fr[-1]
    r1 = radius(len(line) - 1)
    for f, fwd in ((0.75, caps[1] * 0.55), (0.0, caps[1])):
        row = ring(line[-1] + t1 * fwd, t1, n1, r1 * f)
        rows.append(row)
        uvs.append([uv(len(line) - 1, a, p) for a, p in zip(cols, row)])
    return rows, uvs


def hull_band(z0, shapes, prof, uv, n=24):
    """A band round the pole and what is clamped to it at height z0: its outline the hull of
    shapes (2D point lists), set out by each (d, dz) of prof."""
    pts = sorted({(round(p.x, 4), round(p.y, 4)) for s in shapes for p in s})

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
    lower, upper = [], []
    for p in pts:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
            lower.pop()
        lower.append(p)
    for p in reversed(pts):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
            upper.pop()
        upper.append(p)
    hull = [Vector(p) for p in lower[:-1] + upper[:-1]]
    c = sum(hull, Vector((0, 0))) / len(hull)

    def reach(u):
        best = 0.0
        for a, b in zip(hull, hull[1:] + hull[:1]):
            e = b - a
            den = u.x * (-e.y) - u.y * (-e.x)
            if abs(den) < 1e-9:
                continue
            w = a - c
            s = (w.x * (-e.y) - w.y * (-e.x)) / den
            t = (u.x * w.y - u.y * w.x) / den
            if s > 0 and -1e-6 <= t <= 1 + 1e-6:
                best = max(best, s)
        return best
    cols = [j / n for j in range(n + 1)]
    dirs = [Vector((math.cos(2 * math.pi * a), math.sin(2 * math.pi * a))) for a in cols]
    rows = []
    for d, dz in prof:
        rows.append([Vector((c.x + u.x * (reach(u) + d), c.y + u.y * (reach(u) + d), z0 + dz)) for u in dirs])
    rows.append(rows[0])
    uvs = [[uv(a, p) for a, p in zip(cols, row)] for row in rows]
    return rows, uvs, Vector((c.x, c.y, 0))


def circle(c, r, n=24):
    return [Vector((c[0] + r * math.cos(2 * math.pi * k / n), c[1] + r * math.sin(2 * math.pi * k / n))) for k in range(n)]


def rect(x0, x1, y0, y1):
    return [Vector((x0, y0)), Vector((x1, y0)), Vector((x1, y1)), Vector((x0, y1))]


# --- the pole -----------------------------------------------------------------------------
def pole_r(z):
    return 5.45 if z <= 191.27 else 5.45 + (3.95 - 5.45) * (z - 191.27) / (328.94 - 191.27)


def pole_uv(a, z):
    return (-1.992 + 0.438 * a, 0.332 + 0.014205 * (z - 42.11))


SEAM = Vector((math.cos(math.radians(-135)), math.sin(math.radians(-135)), 0))
O = Vector((0, 0, 0))
prof = [(0.0, 41.0), (5.45, 41.0)] + [(pole_r(z), z) for z in (191.27, 328.94)]
prof += [(3.85, 329.6), (3.4, 330.3), (2.5, 330.85), (1.3, 331.1), (0.0, 331.2)]
rows, uvs = lathe_rows(prof, 24, O, Z, SEAM, lambda a, k: pole_uv(a, prof[k][1]))
bm = bmesh.new()
grid(bm, rows, uvs)
pole = piece(bm, "pole", POLE)


# --- the base: plinth, twelve flutes on the taper, a bead and a shoulder up to the pole ----
def base_r(z):
    return 13.51 + (11.09 - 13.51) * z / 38.08


def base_v(z):
    return 1.002 + 0.941 * z / 38.08 if z <= 38.08 else min(1.997, 1.943 + 0.054 * (z - 38.08) / 4.03)


TILE_FLUTES = (0.105, 0.27, 0.449, 0.625, 0.793, 0.957)
flute_a = sorted(((c - 0.838 + n) / 2) % 1.0 for c in TILE_FLUTES for n in (0, 1, 2))
flute_a = sorted({round(a, 6) for a in flute_a})[:12]
HW = 0.62 / (2 * math.pi * 12.3)  # half a flute's width, as a share of a turn
cols = {0.0, 1.0}
for fa in flute_a:
    for t in (-1, -0.45, 0.45, 1):
        cols.add(round((fa + t * HW) % 1.0, 6))
    cols.add(round((fa + 0.5 / 12) % 1.0, 6))  # one between each two
cols = sorted(cols)


def flute_depth(a):
    best = 0.0
    for fa in flute_a:
        t = ((a - fa + 0.5) % 1.0 - 0.5) / HW
        if abs(t) < 1:
            best = max(best, math.sqrt(1 - t * t))
    return best


def ramp(z):
    s = min(1.0, max(0.0, (z - 4.0) / 1.0), max(0.0, (36.5 - z) / 1.0))
    return s * s * (3 - 2 * s)


base_prof = [(0.0, 0.0), (13.95, 0.0), (13.95, 0.8), (13.6, 1.4), (13.45, 2.0), (13.48, 2.8)]
base_prof += [(base_r(z), z) for z in (4.0, 4.5, 5.0, 35.5, 36.0, 36.5, 37.4)]
base_prof += [(11.3, 37.95), (11.45, 38.5), (11.1, 39.1), (8.5, 40.4), (6.45, 41.55), (6.4, 42.2), (6.4, 42.85),
              (5.45, 43.1), (0.0, 43.1)]
rows, uvs = [], []
for r, z in base_prof:
    row = []
    for a in cols:
        rr = r * (1 - 0.035 * flute_depth(a) * ramp(z)) if 3.0 < z < 37.5 else r
        th = math.radians(-135) + 2 * math.pi * a
        row.append(Vector((rr * math.cos(th), rr * math.sin(th), z)))
    rows.append(row)
    uvs.append([(-1.162 + 2.0 * a, base_v(z)) for a in cols])
bm = bmesh.new()
grid(bm, rows, uvs)
base = piece(bm, "base", BASE)

# --- the collar: chamfered ends, five grooves on the painted lines -------------------------
COLLAR_U = [(160.66, 2.332), (162.3, 2.505), (188.64, 3.329), (191.27, 3.502)]


def collar_u(z):
    for (z0, u0), (z1, u1) in zip(COLLAR_U, COLLAR_U[1:]):
        if z <= z1:
            return u0 + (u1 - u0) * (z - z0) / (z1 - z0)
    return COLLAR_U[-1][1]


prof = [(5.0, 160.66), (5.45, 160.66), (8.2, 162.0), (8.71, 162.55)]
for zc in (166.14, 171.5, 176.75, 181.48, 186.76):
    prof += [(8.71, zc - 0.55), (8.45, zc), (8.71, zc + 0.55)]
prof += [(8.71, 188.4), (8.2, 188.95), (5.45, 191.27), (5.0, 191.27)]
seam_y = Y  # the collar's seam faces +y, its v running back from there
rows, uvs = lathe_rows(prof, 28, O, -Z, seam_y,
                       lambda a, k: (collar_u(prof[k][1]), 3.197 + 0.639 * a))
rows = [[Vector((p.x, p.y, -p.z)) for p in row] for row in rows]  # turned about -z: back up
bm = bmesh.new()
grid(bm, rows + [rows[0]], uvs + [uvs[0]])
collar = piece(bm, "collar", BASE)

# --- the mast arm -------------------------------------------------------------------------
MAST = [Vector((0, -0.07, 179.2)), Vector((-0.23, -39.22, 209.48)), Vector((0, -90.4, 231.6)),
        Vector((0, -138.07, 234.9))]
MAST_R, MAST_V = (4.95, 3.84, 3.15, 2.3), (-0.345, 0.082, 0.845, 1.62)
samples = catmull(MAST, 6)
line = [s[0] for s in samples]


def mast_r(i):
    _, span, t = samples[i]
    return MAST_R[span] + (MAST_R[span + 1] - MAST_R[span]) * t


def mast_uv(i, a, p):
    _, span, t = samples[i]
    return (2.444 - 0.416 * a, MAST_V[span] + (MAST_V[span + 1] - MAST_V[span]) * t)


rows, uvs = sweep(line, mast_r, mast_uv, 20, -X, caps=(0.0, 0.9))
bm = bmesh.new()
grid(bm, rows, uvs)
mast = piece(bm, "mast arm", POLE)

# --- the lamp's arm, strapped to the pole ------------------------------------------------
LAMP = [Vector((0.39, -7.25, 264.52)), Vector((0.39, -7.46, 281.35)), Vector((0.39, -13.05, 292.9)),
        Vector((0.39, -23.52, 305.27)), Vector((0.39, -38.27, 316.0)), Vector((0.39, -53.46, 321.32)),
        Vector((0.39, -74.99, 322.56))]
LAMP_R = (2.95, 2.3, 1.92, 1.67, 1.34, 1.235, 1.1)
LAMP_V = (0.013, 0.157, 0.206, 0.327, 0.483, 0.62, 0.825)
lsamp = catmull(LAMP, 4)
line = [s[0] for s in lsamp]


def lamp_r(i):
    _, span, t = lsamp[i]
    return LAMP_R[span] + (LAMP_R[span + 1] - LAMP_R[span]) * t


def lamp_uv(i, a, p):
    _, span, t = lsamp[i]
    return (0.739 - 0.0403 * (p.x - 0.39), LAMP_V[span] + (LAMP_V[span + 1] - LAMP_V[span]) * t)


rows, uvs = sweep(line, lamp_r, lamp_uv, 16, X, caps=(1.2, 0.0))
bm = bmesh.new()
grid(bm, rows, uvs)
lamp_arm = piece(bm, "lamp arm", POLE)

band_prof = [(-0.1, -0.6), (0.2, -0.55), (0.2, 0.55), (-0.1, 0.6)]
straps = []
for z0 in (268.0, 277.5):
    shapes = [circle((0, 0), pole_r(z0)), circle((0.39, -7.25 - 0.012 * (z0 - 264.52)), 2.95 - 0.04 * (z0 - 264.52))]
    rows, uvs, c = hull_band(z0, shapes, band_prof, lambda a, p: pole_uv(a, p.z))
    bm = bmesh.new()
    grid(bm, rows, uvs)
    straps.append(piece(bm, "strap", POLE))

# --- the lamp's head and lens -------------------------------------------------------------
HEAD = [(-71.6, 2.6, 320.6, 322.9), (-72.3, 3.5, 320.0, 323.4), (-74.6, 5.9, 318.5, 324.9), (-79.0, 6.9, 318.45, 326.4),
        (-85.0, 7.6, 318.6, 327.9), (-91.0, 8.2, 319.1, 328.9), (-96.0, 8.7, 319.9, 328.2), (-99.6, 8.9, 320.9, 326.3),
        (-101.3, 7.8, 321.7, 324.9), (-101.85, 6.4, 322.2, 324.0)]


def head_outline(w, zb, zt):
    h = zt - zb
    poly = [(w, zb), (w, zb + 0.4 * h), (0.55 * w, zt), (-0.55 * w, zt), (-w, zb + 0.4 * h), (-w, zb)]
    return rounded(poly, [0.45, 0.45 * w, 0.35 * w, 0.35 * w, 0.45 * w, 0.45], 3)


bm = bmesh.new()
loft(bm, [[Vector((p.x, y, p.y)) for p in head_outline(w, zb, zt)] for y, w, zb, zt in HEAD])
head = piece(bm, "lamp head", POLE, own_planes(POLE, lambda p: p.y < -71 and abs(p.x) > 3.0))
bm = bmesh.new()  # the sleeve where the arm goes in
rows, uvs = lathe_rows([(1.1, 0.0), (1.55, 0.0), (1.62, 0.25), (1.62, 2.1), (1.5, 2.3), (1.1, 2.3)], 16,
                       Vector((0.39, -69.6, 322.5)), -Y, X, lambda a, k: (0.739, 0.8))
grid(bm, rows + [rows[0]], uvs + [uvs[0]])
sleeve = piece(bm, "sleeve", POLE)
kit.plane_uvs(sleeve, planes=own_planes(POLE, lambda p: p.y < -40 and abs(p.x - 0.39) < 2.0 and p.z > 319.5))

LENS_ST = [(-76.4, 0.6, 318.55, 318.4), (-77.2, 2.3, 318.5, 317.45), (-79.0, 3.7, 318.55, 317.5), (-88.0, 4.6, 318.9, 317.55),
           (-97.4, 5.3, 319.95, 317.7), (-98.6, 4.1, 320.6, 318.3), (-99.2, 1.2, 320.8, 320.2)]


def bowl(w, zr, zl, n=10):
    pts = [Vector((w * math.cos(math.pi * k / n), zr - (zr - zl) * math.sin(math.pi * k / n))) for k in range(n + 1)]
    return pts + [Vector((-w * 0.5, zr + 0.4)), Vector((w * 0.5, zr + 0.4))]


bm = bmesh.new()
loft(bm, [[Vector((p.x, y, p.y)) for p in bowl(w, zr, zl)][::-1] for y, w, zr, zl in LENS_ST])
lamp_lens = piece(bm, "lamp lens", LENS, own_planes(LENS, lambda p: True))

# --- the cross bar ------------------------------------------------------------------------
bm = bmesh.new()
block(bm, "x", (-43.81, -7.51, 237.99), (43.81, -3.24, 242.26), 0.6, 0.25)
crossbar = piece(bm, "cross bar", POLE, own_planes(POLE, lambda p: abs(abs(p.x) - 43.81) < 0.1 or
                                                   (abs(p.x) > 6 and 237.9 < p.z < 242.4)))

# --- the signals ------------------------------------------------------------------------
# per head: lens x, its lamps' (y, z) centres top to bottom, the plate (x0, x1, y0, y1, z0, z1),
# the back box's back and front (x, y0, y1, z0, z1), the door rings' back and front x
HEADS = [dict(xl=12.63, lamps=[(-137.55, 216.29), (-137.55, 203.43), (-137.55, 190.57)],
              plate=(2.98, 3.34, -146.6, -128.56, 179.97, 227.36),
              box=((-4.64, -141.26, -133.85, 185.55, 221.8), (3.0, -144.72, -130.39, 183.07, 224.28)),
              rim=(9.89, 11.79)),
         dict(xl=13.8, lamps=[(20.7, 147.7), (20.7, 134.9), (20.7, 122.0)],
              plate=(4.1, 4.5, 11.6, 29.7, 111.4, 158.8),
              box=((-3.5, 16.98, 24.38, 117.0, 153.24), (4.14, 13.51, 27.85, 114.51, 155.72)),
              rim=(11.0, 12.9))]
COLOURS = ("lightred", "lightyellow", "lightgreen")
SIDES = 16


def around(c, x, r, a, ry=None):
    """A point at x on a ring about the x axis through c, a from the bottom toward -y."""
    th = 2 * math.pi * a
    return Vector((x, c[0] - (ry or r) * math.sin(th), c[1] - r * math.cos(th)))


signals = []
for hd in HEADS:
    xl = hd["xl"]
    rb, rf = hd["rim"]
    cb = hd["plate"][1]
    for (cy, cz), colour in zip(hd["lamps"], COLOURS):
        c = (cy, cz)
        cols = [j / SIDES for j in range(SIDES + 1)]
        # the domed lens
        prof = [(0.0, -0.3), (4.79, -0.3), (4.79, 0.0), (3.6, 0.3), (2.0, 0.46), (0.0, 0.52)]
        rows = [[around(c, xl + h, r, a) for a in cols] for r, h in prof]
        uvs = [[(-1.493 + 0.1043 * (p.y - cy), 2.499 + 0.1065 * (p.z - cz)) for p in row] for row in rows]
        bm = bmesh.new()
        grid(bm, rows, uvs)
        signals.append(piece(bm, "lens", colour))
        # the can behind, a bead at its front
        prof = [(0.0, cb), (1.0, cb), (1.0, rb - 0.6), (1.06, rb - 0.35), (1.0, rb), (0.0, rb)]
        rows = [[around(c, x, 4.1 * f, a, 3.5 * f) for a in cols] for f, x in prof]
        uvs = [[(0.016 + a, 1.008 - 0.0597 * (x - cb)) for a in cols] for _, x in prof]
        bm = bmesh.new()
        grid(bm, rows, uvs)
        signals.append(piece(bm, "can", HOODS))
        # the door ring
        prof = [(0.0, rb), (5.3, rb), (5.64, rb + 0.3), (5.64, rf - 0.25), (5.45, rf), (0.0, rf)]
        rows = [[around(c, x, r, a) for a in cols] for r, x in prof]
        uvs = [[(0.066 + a, max(0.504, 0.618 - 0.06 * (x - rb))) for a in cols] for _, x in prof]
        bm = bmesh.new()
        grid(bm, rows, uvs)
        signals.append(piece(bm, "door ring", HOODS))
        # the visor: a wall round the lens, its front cut on the slant with a rolled lip

        def edge(a):
            return xl + 4.375 - 3.085 * math.cos(2 * math.pi * a)
        xv = rf - 0.1
        spec = [(5.22, lambda a: xv, "o"), (5.22, lambda a: edge(a) - 0.14, "o"), (5.12, lambda a: edge(a) - 0.02, "o"),
                (5.0, lambda a: edge(a), "i"), (4.88, lambda a: edge(a) - 0.04, "i"), (4.79, lambda a: edge(a) - 0.16, "i"),
                (4.79, lambda a: xl - 0.05, "i"), (5.22, lambda a: xv, "o")]
        rows = [[around(c, fx(a), r, a) for a in cols] for r, fx, _ in spec]
        uvs = [[(0.066 + a, 0.505 - 0.0582 * (fx(a) - (xl - 0.85)) if side == "o" else 0.454 - 0.0598 * (fx(a) - xl))
                for a in cols] for r, fx, side in spec]
        bm = bmesh.new()
        grid(bm, rows, uvs)
        signals.append(piece(bm, "visor", HOODS))
    # the back plate and box
    x0, x1, y0, y1, z0, z1 = hd["plate"]
    bm = bmesh.new()
    block(bm, "x", (x0, y0, z0), (x1, y1, z1), 1.6, 0.08)
    signals.append(piece(bm, "plate", GRAF, own_planes(GRAF, inside((x0, y0, z0), (x1, y1, z1)))))
    back, front = hd["box"]
    bm = bmesh.new()
    frustum(bm, back, front, 0.8, 0.3)
    lo = (back[0], min(back[1], front[1]), min(back[3], front[3]))
    hi = (front[0], max(back[2], front[2]), max(back[4], front[4]))
    signals.append(piece(bm, "back box", GRAF, own_planes(GRAF, inside(lo, hi))))

# the hanger at the mast's end and its rod down to the head, a nut on the box
rows, uvs = lathe_rows([(0.0, 231.34), (2.4, 231.34), (2.63, 231.6), (2.63, 236.95), (2.4, 237.24), (0.0, 237.24)], 20,
                       Vector((0, -137.51, 0)), Z, -Y, lambda a, k: (a, 0.159))
bm = bmesh.new()
grid(bm, rows, uvs)
hanger = piece(bm, "hanger", HOODS, own_planes(HOODS, inside((-2.7, -141.3, 231.3), (2.7, -133.7, 237.3))))
rod_c = Vector((-0.4, -137.23, 0))
rows, uvs = lathe_rows([(0.0, 223.0), (0.9, 223.0), (0.9, 231.5), (0.0, 231.5)], 10, rod_c, Z, X, lambda a, k: (0.5, a))
bm = bmesh.new()
grid(bm, rows, uvs)
rod = piece(bm, "rod", HOODS, own_planes(HOODS, inside((-1.4, -138.23, 222.44), (0.6, -136.23, 232.76))))
rows, uvs = lathe_rows([(0.0, 224.28), (1.55, 224.28), (1.55, 225.2), (1.3, 225.45), (0.0, 225.45)], 6, rod_c, Z, X,
                       lambda a, k: (0.5, a))
bm = bmesh.new()
grid(bm, rows, uvs)
nut = piece(bm, "nut", HOODS, own_planes(HOODS, inside((-1.4, -138.23, 222.44), (0.6, -136.23, 232.76))))

# --- the walk sign: its box, the original's face, a hood round it ------------------------
bm = bmesh.new()
frustum(bm, (-17.45, 11.45, 28.53, 86.76, 103.85), (3.17, 10.0, 29.98, 85.32, 105.3), 0.9, 0.35)
ped_box = piece(bm, "walk box", GRAF, own_planes(GRAF, inside((-17.45, 10.0, 85.32), (3.17, 29.98, 105.3))))


def copy_original(mat, label):
    bm = bmesh.new()
    bm.from_mesh(ctx.sources[mat].data)
    bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the extracted model is wound clockwise
    ob = kit.mesh(bm, label, mat)
    with bpy.context.temp_override(object=ob, active_object=ob):
        bpy.ops.mesh.customdata_custom_splitnormals_clear()
    return ob


ped_face = copy_original(PED, "walk face")
outer = rrect((9.3, 84.45), (30.5, 105.95), 1.3, 0.0, 3)
inner = rrect((9.95, 85.1), (29.85, 105.3), 0.9, 0.0, 3)


def hood_x(z):
    return 3.9 + 3.6 * (z - 84.45) / 21.5


secs = [[Vector((3.3, p.x, p.y)) for p in outer], [Vector((hood_x(p.y) - 0.12, p.x, p.y)) for p in outer],
        [Vector((hood_x(p.y), q.x * 0.5 + p.x * 0.5, q.y * 0.5 + p.y * 0.5)) for p, q in zip(outer, inner)],
        [Vector((hood_x(q.y) - 0.12, q.x, q.y)) for q in inner], [Vector((3.95, q.x, q.y)) for q in inner],
        [Vector((3.3, p.x, p.y)) for p in outer]]
bm = bmesh.new()
loft(bm, secs, cap=False)
ped_hood = piece(bm, "walk hood", GRAF, own_planes(GRAF, inside((3.31, 9.27, 84.45), (7.52, 30.51, 105.95))))

# --- the brackets and the clamp blocks they hang from ------------------------------------
BRACKETS = [([Vector((-7.9, 2.2, 122.04)), Vector((-7.9, 21.13, 122.04)), Vector((-3.0, 21.13, 122.04))], 1.35),
            ([Vector((-7.4, 2.2, 147.95)), Vector((-7.4, 21.13, 147.95)), Vector((-3.0, 21.13, 147.95))], 1.4),
            ([Vector((-6.0, -1.45, 100.7)), Vector((-12.0, -1.45, 100.7)), Vector((-12.0, 16.08, 100.7))], 1.3),
            ([Vector((-6.0, -0.6, 81.9)), Vector((-11.9, -0.6, 81.9)), Vector((-11.9, 18.85, 81.9)),
              Vector((-11.9, 18.85, 87.0))], 1.3)]
brackets = []
for path, r in BRACKETS:
    line = fillet(path, 2.6, 5)
    rows, uvs = sweep(line, lambda i: r, lambda i, a, p: (0.167, 0.2 + 0.6 * a), 12, Z if abs(path[1].z - path[0].z) < 1 else X,
                      caps=(0.0, 0.0))
    bm = bmesh.new()
    grid(bm, rows, uvs)
    brackets.append(piece(bm, "bracket", HOODS))

CLAMPS = [((-7.33, -3.93, 77.33), (-3.9, 3.93, 94.74)), ((-10.14, -3.93, 133.13), (-3.9, 3.93, 150.54)),
          ((-10.14, -3.93, 118.52), (-3.9, 3.93, 126.56))]
clamps = []
for lo, hi in CLAMPS:
    bm = bmesh.new()
    block(bm, "z", lo, hi, 0.55, 0.3)
    clamps.append(piece(bm, "clamp", GRAF, own_planes(GRAF, inside((lo[0], lo[1], lo[2]), (-4.39, hi[1], hi[2]), 0.1))))
    for z0 in (lo[2] + 1.3, hi[2] - 1.3):
        shapes = [circle((0, 0), pole_r(z0)), rect(lo[0] + 0.4, -4.0, lo[1] + 0.4, hi[1] - 0.4)]
        rows, uvs, c = hull_band(z0, shapes, band_prof, lambda a, p: pole_uv(a, p.z))
        bm = bmesh.new()
        grid(bm, rows, uvs)
        clamps.append(piece(bm, "strap", POLE))

parts = [pole, base, collar, mast, lamp_arm, head, sleeve, lamp_lens, crossbar, hanger, rod, nut, ped_box, ped_face,
         ped_hood] + straps + signals + brackets + clamps
kit.finish(parts, sharp=40)
