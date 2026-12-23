"""Build the bus-stop lamp post (models/scenery/street/pierlightb) anew: the base turned with a
plinth, a cove, a roll and a bell with raised rings where the picture paints its lines; the pole
round, with six real flutes on the painted ones; the swan-neck arm a smooth round tube held to the
pole by two straps; the lantern's hood with a rolled lip and rings, its globe smooth with a drop
at the foot; the finial an urn, a bead and a ball (the original is twelve- and eight-sided, its
arm a five-sided tube of straight runs, its flutes and rings only painted).

    Blender --background --python tools/blender/prop_pierlight.py -- tools/props/pierlightb.json

Recipe: {"model": "models/scenery/street/pierlightb/pierlightb.mdl", "method": "build"}

Measured from the original (one material, pierlightbsuper): the pole's axis at x -0.01, y -0.73,
r 3.43 at z -59.43 to 1.73 at 77.51; the base's rings r 10.72 at -89.42 and -83.22, 7.39 at
-79.84, 9.24 at -77.30; the finial's r 3.07 at 80.05 up to a point at 87.21; the lantern's axis at
x -0.05, y 43.38, the globe from a point at 31.81 to r 8.98 at 38.30 and 6.48 at 43.79, the hood
up to r 2.49 at 51.0 and the arm's foot at 56.41. Its mappings, each part's angle from -x:
  base   u 0.004 + 0.492 a, v 0.753 + 0.00817 (z + 89.42)
  pole   u 1.313 - 0.017993 (z + 59.43), v 0.016 + 0.732 a (made 0.75 a here, so the picture's
         six flutes, 64 rows apart, go round exactly)
  hood   u 0.004 + 0.246 a, v 0.753 + 0.0195 (z - 43.79)
  globe  u 0.503 + 0.49 a,  v 0.754 + 0.02037 (z - 31.81)
  finial u 0.004 + 0.246 a, v 0.753 + 0.0253 (z - 77.51)
  arm    u 1.30 down to 0.13 along it, v 0.2 to 0.243 round it
The painted lines of the base's and hood's strip lie at rows 5, 14, 31, 67, 95 and 108; the
pole's dark bands centre on v 0.0293 + k 0.125 and take 42% of each period.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "pierlightbsuper"
POLE = Vector((-0.01, -0.73))
LAMP = Vector((-0.05, 43.38))
ROWS = (5, 14, 31, 67, 95, 108)  # the strip's painted lines


def strip_z(v0, dv, z0):
    """The heights of the strip's painted lines on a part mapped v = v0 + dv (z - z0)."""
    return [z0 + ((1 - r / 512) - v0) / dv for r in ROWS]


def arc(rc, zc, rr, rz, a0, a1, n):
    """Points on an ellipse about (rc, zc), angles in degrees from +r toward +z."""
    return [(rc + rr * math.cos(math.radians(a0 + (a1 - a0) * k / n)),
             zc + rz * math.sin(math.radians(a0 + (a1 - a0) * k / n))) for k in range(n + 1)]


def ring(base, z0, proud, h, n=2):
    """A half-round ring on a profile r = base(z), centred at z0."""
    return [(base(z) + proud * math.sqrt(max(0.0, 1 - (2 * (z - z0) / h) ** 2)), z)
            for z in (z0 - h / 2 + h * k / n for k in range(n + 1))]


def grid(bm, pts, uvs):
    """Quads between rows of points (each row a closed loop given with its first point again at
    the end), wound outward when the rows climb with the columns running anticlockwise."""
    layer = bm.loops.layers.uv.verify()
    vs = [[bm.verts.new(p) for p in row] for row in pts]
    for i in range(len(pts) - 1):
        for j in range(len(pts[i]) - 1):
            ids = [(i, j), (i, j + 1), (i + 1, j + 1), (i + 1, j)]
            if (pts[i][j] - pts[i][j + 1]).length < 1e-6:
                ids.pop(1)
            elif (pts[i + 1][j] - pts[i + 1][j + 1]).length < 1e-6:
                ids.pop(3)
            f = bm.faces.new([vs[a][b] for a, b in ids])
            for loop, (a, b) in zip(f.loops, ids):
                loop[layer].uv = uvs[a][b]


def lathe(label, prof, sides, axis, uv):
    """A part turned about a vertical axis from (r, z) points, bottom to top; uv(a, z) with a the
    share of a turn from -x, anticlockwise."""
    bm = bmesh.new()
    cols = [k / sides for k in range(sides + 1)]
    pts = [[Vector((axis.x - r * math.cos(2 * math.pi * a), axis.y - r * math.sin(2 * math.pi * a), z))
            for a in cols] for r, z in prof]
    grid(bm, pts, [[uv(a, z) for a in cols] for _, z in prof])
    return kit.mesh(bm, label, MAT)


# the base: plinth, groove, upper plinth, cove, roll, bell with two rings, collar with a bead
z_lines = strip_z(0.753, 0.00817, -89.42)  # -60.4, -62.5, -66.6, -75.2, -81.9, -85.0
cone = lambda z: 9.24 - 0.3251 * (z + 77.3)  # the original's bell, straight


def bell(z):
    lift = 0.9 * max(0.0, 1 - (z + 77.0) / 5) ** 2  # drawn in above the roll
    hollow = 0.25 * math.sin(math.pi * (z + 72) / 9.4) if -72 < z < -62.6 else 0.0
    return cone(z) - lift - hollow


prof = [(10.72, -89.42)]
prof += arc(10.42, -85.6, 0.3, 0.3, 0, 90, 2)
prof += [(10.25, -85.3)] + arc(10.25, -84.75, 0.3, 0.25, -90, 0, 2)[1:]
prof += [(10.55, -83.8)] + arc(10.25, -83.8, 0.3, 0.3, 0, 90, 2)[1:]
prof += [(10.0 - 2.4 * math.sin(math.radians(t)), -80.05 - 3.4 * math.cos(math.radians(t))) for t in range(0, 91, 30)]
prof += [(7.39, -79.84)] + arc(8.0, -78.55, 1.3, 1.3, -90, 90, 4)[1:]
prof += [(bell(z), z) for z in (-77.0, -76.2)]
prof += ring(bell, z_lines[3], 0.3, 0.8)
prof += [(bell(z), z) for z in (-72.5, -69.5, -67.6)]
prof += ring(bell, z_lines[2], 0.3, 0.8)
prof += [(bell(z), z) for z in (-64.5, -62.6)]
prof += [(4.75, -62.45)] + arc(4.55, -61.6, 0.2, 0.2, 0, 90, 2)[1:]
prof += [(4.15, -61.0)] + ring(lambda z: 4.12, z_lines[0], 0.28, 0.7)
prof += [(3.85, -59.75), (3.85, -59.43), (3.43, -59.43)]
base = lathe("base", prof, 28, POLE, lambda a, z: (0.004 + 0.492 * a, 0.753 + 0.00817 * (z + 89.42)))

# the pole: six flutes on the painted bands, fading out at both ends
FLUTE_C, FLUTE_W, DEPTH = 0.0293 / 0.75, 0.21, 0.10
offs = (-0.5, -FLUTE_W, -0.14, -0.07, 0.0, 0.07, 0.14, FLUTE_W)
cols = sorted({round((FLUTE_C + (p + t) / 6) % 1.0, 6) for p in range(6) for t in offs} | {0.0}) + [1.0]


def pole_r(z):
    return 3.43 + (1.73 - 3.43) * (z + 59.43) / 136.94


def ramp(z):
    s = min(1.0, max(0.0, (z + 58.9) / 1.5), max(0.0, (77.0 - z) / 1.4))
    return s * s * (3 - 2 * s)


def flute(a):
    t = ((a - FLUTE_C) * 6 + 0.5) % 1.0 - 0.5
    return math.sqrt(max(0.0, 1 - (t / FLUTE_W) ** 2))


pz = (-59.43, -58.9, -58.15, -57.4, 75.6, 76.3, 77.0, 77.51)
pts = [[Vector((POLE.x - pole_r(z) * (1 - DEPTH * flute(a) * ramp(z)) * math.cos(2 * math.pi * a),
                POLE.y - pole_r(z) * (1 - DEPTH * flute(a) * ramp(z)) * math.sin(2 * math.pi * a), z))
        for a in cols] for z in pz]
bm = bmesh.new()
grid(bm, pts, [[(1.313 - 0.017993 * (z + 59.43), 0.75 * a) for a in cols] for z in pz])
pole = kit.mesh(bm, "pole", MAT)

# the finial: a collar, an urn, a neck, a bead, a ball and a point
prof = [(1.73, 77.51), (2.05, 77.6)] + arc(1.9, 78.15, 0.15, 0.15, 0, 90, 2)[1:]
prof += [(1.8, 78.45), (2.3, 78.75), (2.85, 79.35), (3.07, 80.1), (2.95, 80.8), (2.55, 81.7), (1.9, 82.7),
         (1.35, 83.7), (1.05, 84.5)]
prof += ring(lambda z: 1.0, 84.95, 0.3, 0.5, 2)
prof += arc(0.0, 86.0, 1.05, 1.05, -70, 75, 5)
prof += [(0.18, 87.3), (0.0, 87.8)]
finial = lathe("finial", prof, 16, POLE, lambda a, z: (0.004 + 0.246 * a, 0.753 + 0.0253 * (z - 77.51)))

# the hood: a rolled lip, a hollowed cone with two rings, a collar, a ringed neck, a cap and the
# arm's socket
h_lines = strip_z(0.753, 0.0195, 43.79)  # 55.9, 55.1, 53.4, 49.7, 46.9, 45.6
hood_line = lambda z: 6.6 - 0.553 * (z - 44.3)


def hood_cone(z):
    return hood_line(z) - 0.35 * math.sin(math.pi * min(1.0, max(0.0, (z - 44.3) / 6.3)))


prof = [(6.3, 43.55), (6.9, 43.55)] + arc(6.9, 43.8, 0.25, 0.25, -90, 90, 3)[1:]
prof += [(6.6, 44.3)]
prof += [(hood_cone(z), z) for z in (45.0,)] + ring(hood_cone, h_lines[5], 0.25, 0.6)
prof += [(hood_cone(z), z) for z in (46.9, 48.3)] + ring(hood_cone, h_lines[3], 0.2, 0.5)
prof += [(hood_cone(z), z) for z in (50.6,)]
prof += [(2.85, 50.75)] + arc(2.7, 51.3, 0.15, 0.15, 0, 90, 2)[1:]
neck = lambda z: 2.3 - 0.15 * (z - 51.6)
prof += [(neck(51.6), 51.6), (neck(52.9), 52.9)] + ring(neck, h_lines[2], 0.2, 0.5, 2)
prof += [(neck(54.6), 54.6)] + ring(neck, h_lines[1], 0.18, 0.45, 2)
prof += [(1.75, 55.6)] + arc(1.6, 56.25, 0.15, 0.15, 0, 90, 2)[1:]
prof += [(1.1, 56.4), (1.1, 57.5)] + arc(0.85, 57.5, 0.25, 0.3, 0, 90, 2)[1:] + [(0.7, 57.8)]
hood = lathe("hood", prof, 20, LAMP, lambda a, z: (0.004 + 0.246 * a, min(0.985, 0.753 + 0.0195 * (z - 43.79))))

# the globe: smooth through the original's rings, a drop at its foot
prof = [(0.0, 30.5), (0.3, 30.6), (0.55, 30.95), (0.5, 31.35), (0.75, 31.7), (1.6, 32.05), (3.0, 32.6),
        (4.36, 33.45), (6.2, 34.6), (7.6, 35.8), (8.55, 37.0), (8.98, 38.3), (8.95, 39.6), (8.7, 40.8),
        (8.2, 41.95), (7.4, 42.95), (6.48, 43.79), (6.0, 43.85)]
globe = lathe("globe", prof, 24, LAMP,
              lambda a, z: (0.503 + 0.49 * a, min(0.998, 0.754 + 0.02037 * max(z - 31.81, 0.0))))


# the arm: through the middle of each of the original's sections, a round tube tapering a little
STATIONS = [(1.73, 59.19), (1.86, 66.0), (3.08, 73.4), (6.15, 79.85), (11.97, 86.05), (21.4, 88.55),
            (31.1, 86.25), (37.5, 80.64), (41.26, 73.16), (43.03, 65.25), (43.42, 56.6)]
ARM_X, SIDES = -0.03, 8


def catmull(pts, per):
    """A Catmull-Rom curve through the points, per samples a span."""
    p = [pts[0] * 2 - pts[1]] + pts + [pts[-1] * 2 - pts[-2]]
    out = []
    for i in range(1, len(p) - 2):
        n = per[i - 1]
        for k in range(n):
            t = k / n
            a, b, c, d = p[i - 1], p[i], p[i + 1], p[i + 2]
            out.append(0.5 * ((2 * b) + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t * t
                              + (-a + 3 * b - 3 * c + d) * t ** 3))
    return out + [pts[-1]]


line = catmull([Vector((ARM_X, y, z)) for y, z in STATIONS], (2, 3, 4, 4, 4, 4, 4, 4, 3, 2))
length = [0.0]
for p, q in zip(line, line[1:]):
    length.append(length[-1] + (q - p).length)
X = Vector((1, 0, 0))
phis = [k / SIDES for k in range(SIDES + 1)]


def frame(i):
    t = (line[min(i + 1, len(line) - 1)] - line[max(i - 1, 0)]).normalized()
    return t, t.cross(X)


rows, uvs = [], []
# the foot: a drop below the arm's end, closing it
t0, n0 = frame(0)
for r, back in ((0.0, 1.35), (0.35, 1.25), (0.6, 0.95), (0.62, 0.55), (0.82, 0.2)):
    c = line[0] - t0 * back
    rows.append([c + r * (math.cos(2 * math.pi * f) * X + math.sin(2 * math.pi * f) * n0) for f in phis])
    uvs.append([(1.30, 0.2 + 0.043 * f) for f in phis])
for i, c in enumerate(line):
    t, n = frame(i)
    s = length[i] / length[-1]
    r = 0.78 - 0.1 * s
    rows.append([c + r * (math.cos(2 * math.pi * f) * X + math.sin(2 * math.pi * f) * n) for f in phis])
    uvs.append([(1.30 - 1.17 * s, 0.2 + 0.043 * f) for f in phis])
bm = bmesh.new()
grid(bm, rows, uvs)
arm = kit.mesh(bm, "arm", MAT)


def strap(z0):
    """A band round the pole and the arm together, its inner edges sunk into both."""
    c1, r1 = POLE, pole_r(z0)
    i = min(range(len(line)), key=lambda k: abs(line[k].z - z0) if line[k].y < 5 else 1e9)
    c2, r2 = Vector((line[i].x, line[i].y)), 0.78
    dirs = [k / 24 for k in range(25)]
    prof = [(-0.05, -0.45), (0.17, -0.45), (0.25, -0.37), (0.25, 0.37), (0.17, 0.45), (-0.05, 0.45)]
    pts = []
    for d, dz in prof:
        row = []
        for f in dirs:
            u = Vector((-math.cos(2 * math.pi * f), -math.sin(2 * math.pi * f)))
            c, r = max(((c1, r1), (c2, r2)), key=lambda cr: cr[0].dot(u) + cr[1])
            p = c + u * (r + d)
            row.append(Vector((p.x, p.y, z0 + dz)))
        pts.append(row)
    bm = bmesh.new()
    grid(bm, pts, [[(0.004 + 0.492 * f, 0.80 + 0.0082 * dz) for f in dirs] for _, dz in prof])
    return kit.mesh(bm, "strap", MAT)


kit.finish([base, pole, finial, hood, globe, arm, strap(61.0), strap(71.0)], sharp=40)
