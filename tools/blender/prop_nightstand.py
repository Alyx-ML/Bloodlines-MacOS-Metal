"""Build the haven's bedside table (models/scenery/furniture/nightstandhotel/nightstandhotel) anew:
the top moulded round its edge, with a lip over a real row of beads (the original paints them
on a flat edge) and a fascia under them; the case with rounded corners and a cove up under the
top; the drawer front set proud with eased edges and a raised field; turned knobs; the legs
with their arrises eased, tapering on their inner faces below the shelf; and the shelf as a
frame of rails, its end rails rebated, with the slats as real bars lying in the rebates (the
original's are flat planes).

    Blender --background --python tools/blender/prop_nightstand.py -- tools/props/nightstandhotel.json

Recipe: {"model": "models/scenery/furniture/nightstandhotel/nightstandhotel.mdl", "method": "build"}

Measured from the original (its drawer faces +x): top x -12.52 to 12.39, y -16.52 to 16.52,
z 34.27 to 35.35, its edge painted with a lip (z 35.1 up), a bead row (z 34.59 to 34.91, 44
beads to the picture's width, about 0.79 apart) and a dark fascia; case x -11.87 to 11.74,
y +-15.65, z 27.77 to 34.41; drawer front x 11.74 to 12.35, y +-14.88, z 28.49 to 33.7; knobs
at y -7.0 and 6.54, z 31.37, out to x 13.17, radius 0.83; legs 2 square to z 28.13; the shelf's
frame x -10.43 to 10.29, y +-13.74, z 12.92 to 13.82 round an opening x -8.27 to 8.14,
y +-11.71, eleven slats 1.53 wide every 2 lying on the end rails. Every face but the beads'
takes the mapping of the original's face nearest it facing its way (prop_kit.plane_uvs); the
beads are mapped onto the painted bead row, a painted bead on each.
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "wood"


def rrect(hx, hy, r, seg=2):
    """A rounded rectangle about its middle, anticlockwise, as (a, b) points."""
    r = max(min(r, hx - 1e-3, hy - 1e-3), 0.01)
    pts = []
    for ca, cb, a0 in ((hx - r, hy - r, 0), (-hx + r, hy - r, 90), (-hx + r, -hy + r, 180), (hx - r, -hy + r, 270)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((ca + r * math.cos(a), cb + r * math.sin(a)))
    return pts


def loft(rings, label, caps=True):
    """Closed sections joined in order, the first and last capped."""
    bm = bmesh.new()
    vs = [[bm.verts.new(p) for p in ring] for ring in rings]
    m = len(rings[0])
    for r0, r1 in zip(vs, vs[1:]):
        for j in range(m):
            bm.faces.new((r0[j], r0[(j + 1) % m], r1[(j + 1) % m], r1[j]))
    if caps:
        bm.faces.new(vs[0])
        bm.faces.new(list(reversed(vs[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, MAT)


def moulded(lo, hi, r, profile, label, axis=2):
    """A box moulded round its sides: profile is (outset from the box's sides, height along
    axis) points from one cap to the other; lo and hi are the box's corners."""
    c = [(lo[i] + hi[i]) / 2 for i in range(3)]
    a, b = [i for i in range(3) if i != axis]
    rings = []
    for d, h in profile:
        ring = []
        for p, q in rrect((hi[a] - lo[a]) / 2 + d, (hi[b] - lo[b]) / 2 + d, r + d):
            v = [0.0, 0.0, 0.0]
            v[a], v[b], v[axis] = c[a] + p, c[b] + q, h
            ring.append(Vector(v))
        rings.append(ring)
    return loft(rings, label)


def block(lo, hi, bevel, label):
    bm = bmesh.new()
    for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
        v.co = Vector(tuple(lo[i] if v.co[i] < 0 else hi[i] for i in range(3)))
    bmesh.ops.bevel(bm, geom=list(bm.edges), offset=bevel, segments=1, profile=0.5, affect="EDGES",
                    clamp_overlap=True)
    return kit.mesh(bm, label, MAT)


parts = []

# the top: underside, fascia, the groove the beads lie in, a shadow under the lip, the lip
# rounded over onto the top
TX0, TX1, TY = -12.52, 12.39, 16.52
TOP = [(-1.5, 34.27), (-0.12, 34.27), (-0.05, 34.31), (-0.04, 34.52), (-0.19, 34.55), (-0.19, 34.95),
       (-0.1, 34.99), (0.0, 35.04), (0.0, 35.2), (-0.04, 35.3), (-0.13, 35.35), (-1.5, 35.35)]
parts.append(moulded((TX0, -TY, 0), (TX1, TY, 0), 0.25, TOP, "top"))

# the beads: a half-round cord in the groove, swelling into a bead every pitch, each run
# corner to corner; mapped onto the painted bead row (rows 40.5 to 46.5 of 256, 44 to the
# width, a bead's middle at column 5.4)
BZ, BR, BIN = 34.75, 0.19, 0.19
SWELL = [(0.0, 0.05), (0.33, BR * 0.95), (0.67, BR * 0.95)]


def bead_run(a, b, out, label):
    bm = bmesh.new()
    uv = bm.loops.layers.uv.verify()
    n = max(round((b - a).length / 0.79), 1)
    pitch = (b - a).length / n
    t = (b - a).normalized()
    up = Vector((0, 0, 1))
    angles = (-90, -30, 30, 90)
    rings, coords = [], {}
    for k in range(n + 1):
        for f, r in SWELL if k < n else SWELL[:1]:
            s = (k + f) * pitch
            c = a + t * s
            ring = []
            for th in angles:
                rr = r if abs(th) < 90 else max(r, 0.05)
                v = bm.verts.new(c + rr * (math.cos(math.radians(th)) * out + math.sin(math.radians(th)) * up))
                coords[v] = (0.0097 + s / (pitch * 44), 1 - (43.5 - th / 30) / 256)
                ring.append(v)
            rings.append(ring)
    for r0, r1 in zip(rings, rings[1:]):
        for j in range(len(angles) - 1):
            bm.faces.new((r0[j], r1[j], r1[j + 1], r0[j + 1]))
    bm.faces.new(rings[0])
    bm.faces.new(list(reversed(rings[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    for f in bm.faces:
        for loop in f.loops:
            loop[uv].uv = coords[loop.vert]
    return kit.mesh(bm, label, MAT)


beads = []
bx0, bx1, by = TX0 + BIN, TX1 - BIN, TY - BIN
for a, b, out in (((bx1, -by), (bx1, by), (1, 0)), ((bx0, by), (bx0, -by), (-1, 0)),
                  ((bx0, -by), (bx1, -by), (0, -1)), ((bx1, by), (bx0, by), (0, 1))):
    beads.append(bead_run(Vector((*a, BZ)), Vector((*b, BZ)), Vector((*out, 0)), "beads"))

# the case: a small round at its foot, a cove up under the top
CASE = [(-1.0, 27.77), (-0.07, 27.77), (0.0, 27.84), (0.0, 33.86), (0.02, 34.02), (0.08, 34.13),
        (0.18, 34.21), (0.32, 34.26), (0.32, 34.3), (-1.0, 34.3)]
parts.append(moulded((-11.87, -15.65, 0), (11.74, 15.65, 0), 0.2, CASE, "case"))

# the drawer front: proud of the case, its edges eased, a raised field
DRAWER = [(0.0, 11.7), (0.0, 12.24), (-0.04, 12.31), (-0.13, 12.35), (-0.85, 12.35), (-1.0, 12.42),
          (-1.06, 12.43)]
parts.append(moulded((0, -14.88, 28.49), (0, 14.88, 33.7), 0.15, DRAWER, "drawer", axis=0))

# turned knobs: a rose, a neck, a mushroom head domed at its face
KNOB = [(0.0, 12.4), (0.5, 12.4), (0.5, 12.45), (0.4, 12.5), (0.27, 12.55), (0.3, 12.62), (0.55, 12.7),
        (0.76, 12.8), (0.84, 12.93), (0.82, 13.04), (0.72, 13.13), (0.45, 13.2), (0.0, 13.22)]
for y in (-7.0, 6.54):
    bm = bmesh.new()
    kit.revolve(bm, KNOB, 10)
    rot = Matrix.Rotation(math.radians(90), 4, "Y")  # the profile's z onto x
    bmesh.ops.transform(bm, matrix=Matrix.Translation((0, y, 31.37)) @ rot, verts=bm.verts)
    parts.append(kit.mesh(bm, "knob", MAT))

# the legs: arrises eased, the inner faces tapering below the shelf
CH = 0.14
for x0, x1 in ((8.46, 10.46), (-10.63, -8.63)):
    for y0, y1 in ((11.98, 13.98), (-13.97, -11.97)):
        rings = []
        for z, taper in ((-0.01, 0.42), (6.5, 0.2), (12.9, 0.0), (28.13, 0.0)):
            # the inner faces (those nearer the middle) move toward the outer ones
            xa, xb = (x0 + taper, x1) if x0 > 0 else (x0, x1 - taper)
            ya, yb = (y0 + taper, y1) if y0 > 0 else (y0, y1 - taper)
            hx, hy, cx, cy = (xb - xa) / 2, (yb - ya) / 2, (xa + xb) / 2, (ya + yb) / 2
            rings.append([Vector((cx + p, cy + q, z)) for p, q in
                          ((hx, hy - CH), (hx - CH, hy), (-hx + CH, hy), (-hx, hy - CH),
                           (-hx, -hy + CH), (-hx + CH, -hy), (hx - CH, -hy), (hx, -hy + CH))])
        parts.append(loft(rings, "leg"))

# the shelf: long rails, end rails rebated for the slats, the slats lying in the rebates
FZ0, FZ1, SZ0 = 12.92, 13.82, 13.31
for y0, y1 in ((11.71, 13.74), (-13.74, -11.71)):
    parts.append(block((-10.43, y0, FZ0), (10.29, y1, FZ1), 0.08, "rail"))
for xo, xi, xr in ((10.29, 8.14, 9.8), (-10.43, -8.27, -9.93)):
    lo, hi = min(xo, xi), max(xo, xi)
    parts.append(block((lo, -11.71, FZ0), (hi, 11.71, SZ0), 0.05, "rail"))
    parts.append(block((min(xo, xr), -11.71, SZ0 - 0.05), (max(xo, xr), 11.71, FZ1), 0.08, "rail"))
for k in range(11):
    y = -9.955 + 2 * k
    parts.append(block((-9.88, y - 0.765, SZ0), (9.75, y + 0.765, 13.61), 0.07, "slat"))

planes = kit.Planes(MAT)
# the top, case and drawer are drawn with fewer texels than the legs and slats, but every new
# face lies on or by the original face it should take its picture from, so none is passed over
planes.tris = [(pts, uvs, n, True) for pts, uvs, n, _ in planes.tris]
for ob in parts:
    kit.plane_uvs(ob, planes=planes)
kit.finish(parts + beads, sharp=40)
