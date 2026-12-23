"""Build the haven's wardrobe (models/scenery/furniture/armoire/armoire) anew: the doors as real
doors standing proud of the case, each a frame round a veneered panel with an arched head, a
moulding stepping down from the frame to the panel, the carved spandrels over the arch and the
carved scrolls in the panel's lower corners raised from the wood (the original paints all of it
on one flat front); an astragal over the doors' meeting edges and a turned knob on each door;
the cornice and the waist moulded round the case; the crest on top with ogee shoulders under a
bullnosed cap; the apron's scalloped edge rounded over, with its carved cartouche raised. The
original's turned legs and their stretcher are kept as they are.

    Blender --background --python tools/blender/prop_armoire.py -- tools/props/armoire.json

Recipe: {"model": "models/scenery/furniture/armoire/armoire.mdl", "method": "build"}

Measured from the original (its doors face +x): the case x +-12.47, y +-24.12, z 34.95 to
74.84, its front mapped 6.265 texels a unit across (y -24.12 at column 15.2) and 6.22 up
(z 74.84 at row 41.7); the painted doors y -22.36 to 22.36, z 35.95 to 74.55, meeting at y 0;
each door's panel y 2.6 to 20.32 from the middle, z 38.0 to 70.28 at its shoulders, the arch
over it y 6.42 to 16.49 rising to 73.66; the cornice z 74.84 to 78.04, out to x 12.89 and
y 24.92; the crest x 10.85 to 12.89, y +-15.1, up to 80.84; the waist z 32.82 to 34.95, out
to x 13.3 and y 25.71 (its sides stand out 1.92 times as far as its front); the base x -12.95
to 12.95, y +-25.05, down to 26.44, its front apron scalloped down to 23.78 between the legs.
The doors and their carvings take the front's picture straight on; every other face takes the
mapping of the original's face nearest it facing its way (prop_kit.plane_uvs).
"""
import math
import os
import sys
from collections import defaultdict

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "armoire"


def rrect(hx, hy, r, seg=2):
    """A rounded rectangle about its middle, anticlockwise, as (a, b) points."""
    r = max(min(r, hx - 1e-3, hy - 1e-3), 0.01)
    pts = []
    for ca, cb, a0 in ((hx - r, hy - r, 0), (-hx + r, hy - r, 90), (-hx + r, -hy + r, 180), (hx - r, -hy + r, 270)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((ca + r * math.cos(a), cb + r * math.sin(a)))
    return pts


def offset(poly, d, limit=3.0):
    """A closed anticlockwise polygon moved d inward (outward for d < 0), corners mitred."""
    n = len(poly)
    out = []
    for i in range(n):
        p0, p1, p2 = poly[i - 1], poly[i], poly[(i + 1) % n]
        ns = []
        for a, b in ((p0, p1), (p1, p2)):
            ta, tb = b[0] - a[0], b[1] - a[1]
            ln = math.hypot(ta, tb)
            ns.append((-tb / ln, ta / ln))
        my, mz = ns[0][0] + ns[1][0], ns[0][1] + ns[1][1]
        k = 1 + ns[0][0] * ns[1][0] + ns[0][1] * ns[1][1]
        s = min(1 / max(k, 1e-6), limit / 2) if k > 1e-6 else 0
        out.append((p1[0] + d * my * s, p1[1] + d * mz * s))
    return out


def clean(poly):
    out = []
    for p in poly:
        if not out or math.hypot(p[0] - out[-1][0], p[1] - out[-1][1]) > 1e-4:
            out.append(p)
    if math.hypot(out[0][0] - out[-1][0], out[0][1] - out[-1][1]) < 1e-4:
        out.pop()
    return out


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


def front(poly, levels, label):
    """A piece on the front from a (y, z) outline: levels are (inset, x) from back to face."""
    return loft([[Vector((x, y, z)) for y, z in offset(poly, d)] for d, x in levels], label)


def moulded(lo, hi, r, profile, label, scale=(1.0, 1.0)):
    """A box moulded round its sides: profile is (outset, z) points from the bottom cap to
    the top one; the outset is scaled per side by scale (x, y)."""
    cx, cy = (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2
    rings = []
    for d, z in profile:
        dx, dy = d * scale[0], d * scale[1]
        hx, hy = (hi[0] - lo[0]) / 2 + dx, (hi[1] - lo[1]) / 2 + dy
        rings.append([Vector((cx + p, cy + q, z)) for p, q in rrect(hx, hy, r + min(dx, dy))])
    return loft(rings, label)


def mirror(poly, about):
    """A (y, z) outline mirrored across y = about, still anticlockwise."""
    return [(2 * about - y, z) for y, z in reversed(poly)]


parts, faced = [], []  # faced: taken straight on from the front's picture

# the case
parts.append(moulded((-12.47, -24.12), (12.47, 24.12), 0.12, [(0, 34.95), (0, 74.84)], "case"))

# the cornice: a bead, a cove, a fillet and an ovolo under the top
CORNICE = [(0.0, 74.84), (0.07, 74.88), (0.11, 74.98), (0.11, 75.1), (0.07, 75.2), (0.08, 75.3), (0.13, 75.42),
           (0.22, 75.8), (0.38, 76.2), (0.6, 76.5), (0.8, 76.66), (0.82, 76.85), (0.9, 76.9), (0.97, 77.08),
           (1.0, 77.35), (1.0, 77.85), (0.96, 77.99), (0.9, 78.04), (0.0, 78.04)]
parts.append(moulded((-12.47, -24.12), (12.47, 24.12), 0.12, CORNICE, "cornice", (0.42, 0.8)))

# the waist: a cove under a round nose, a fillet, a cove up into the case
WAIST = [(0.0, 32.82), (0.47, 32.82), (0.5, 32.9), (0.58, 33.08), (0.7, 33.22), (0.8, 33.32), (0.84, 33.42),
         (0.86, 33.58), (0.83, 33.78), (0.75, 33.96), (0.63, 34.1), (0.6, 34.17), (0.4, 34.17), (0.37, 34.23),
         (0.29, 34.42), (0.15, 34.7), (0.05, 34.88), (0.0, 34.95)]
parts.append(moulded((-12.47, -24.12), (12.47, 24.12), 0.12, WAIST, "waist", (1.0, 1.92)))

# the base's sides and back, a bead along their foot
BASE = [(-0.4, 26.44), (-0.04, 26.44), (0.0, 26.5), (0.0, 26.7), (0.04, 26.76), (0.06, 26.86), (0.04, 26.96),
        (0.0, 27.0), (0.0, 32.82), (-0.4, 32.82)]
parts.append(moulded((-12.95, -25.05), (12.16, 25.05), 0.15, BASE, "base"))

# the apron: its scalloped edge (the original's points, eased) rounded over at the front
half = [(23.28, 26.44), (22.26, 24.06), (21.92, 24.43), (19.55, 26.2), (17.95, 26.35), (16.81, 25.85),
        (16.54, 25.07), (13.7, 24.61), (13.41, 25.76), (9.09, 25.39), (8.52, 25.71), (6.08, 24.61),
        (3.95, 24.14), (1.47, 24.25), (0.0, 23.78)]
edge = kit.chaikin([(-y, z) for y, z in half] + [(y, z) for y, z in reversed(half[:-1])], 1)
apron = clean([(-25.05, 26.44)] + edge + [(25.05, 26.44), (25.05, 32.82), (-25.05, 32.82)])
parts.append(front(apron, [(0, 12.16), (0, 12.84), (0.05, 12.92), (0.12, 12.95)], "apron"))

# the cartouche, its carving raised as a cushion
ring = [(3.4 * math.cos(2 * math.pi * k / 22), 28.2 + 3.0 * math.sin(2 * math.pi * k / 22)) for k in range(22)]
faced.append(loft([[Vector((x, s * y, 28.2 + s * (z - 28.2))) for y, z in ring]
                   for s, x in ((1.0, 12.9), (0.97, 13.03), (0.88, 13.13), (0.7, 13.2), (0.42, 13.24))], "cartouche"))

# the crest: ogee shoulders, a bullnosed cap
def bez(p0, p1, p2, p3, n):
    return [tuple((1 - t) ** 3 * a + 3 * (1 - t) ** 2 * t * b + 3 * (1 - t) * t * t * c + t ** 3 * d
                  for a, b, c, d in zip(p0, p1, p2, p3)) for t in (k / n for k in range(n + 1))]


shoulder = bez((15.1, 78.04), (13.5, 78.1), (13.1, 80.6), (12.03, 80.6), 8)
crest = clean([(-15.1, 78.04)] + shoulder + [(-y, z) for y, z in reversed(shoulder)])
parts.append(front(crest, [(0, 10.85), (0, 12.79), (0.06, 12.85)], "crest"))
CAP = [(-0.3, 80.6), (0.0, 80.6), (0.05, 80.64), (0.08, 80.72), (0.06, 80.8), (0.02, 80.84), (-0.3, 80.84)]
parts.append(moulded((10.85, -12.03), (12.85, 12.03), 0.06, CAP, "crestcap"))

# the doors: y from the middle out, the left door's (y < 0) built and mirrored
DX0, DX1 = 12.47, 12.85  # the doors' back and face
DOOR_Y, DOOR_Z = (-22.36, -0.15), (35.95, 74.55)
YL, YR, ZB, ZS = -20.32, -2.6, 38.0, 70.28  # the panel; ZS its shoulders
YC = (YL + YR) / 2
ARCH_A, ARCH_H, ARCH_N = (16.49 - 6.42) / 2, 73.66 - ZS, 3.2  # half width, rise, squareness


def arch(a, h, t0=0.0, t1=math.pi, n=24):
    out = []
    for k in range(n + 1):
        t = t0 + (t1 - t0) * k / n
        c, s = math.cos(t), math.sin(t)
        out.append((YC + a * math.copysign(abs(c) ** (2 / ARCH_N), c), ZS + h * abs(s) ** (2 / ARCH_N)))
    return out


panel = clean([(YL, ZB), (YR, ZB), (YR, ZS), (YC + ARCH_A, ZS)] + arch(ARCH_A, ARCH_H) + [(YC - ARCH_A, ZS), (YL, ZS)])
DOOR_EDGE = [(0.0, DX0), (0.0, 12.79), (-0.03, 12.835), (-0.08, DX1)]
MOULD = [(0.0, DX1), (0.03, 12.84), (0.07, 12.81), (0.09, 12.77), (0.11, 12.75), (0.17, 12.75), (0.19, 12.73),
         (0.23, 12.7), (0.29, 12.68), (0.36, 12.67)]


def door(sign):
    """One door: the edge rounded, the frame's face, the moulding down to the panel."""
    f = (lambda poly: poly) if sign < 0 else (lambda poly: mirror(poly, 0.0))
    bm = bmesh.new()
    cy, cz = (DOOR_Y[0] + DOOR_Y[1]) / 2, (DOOR_Z[0] + DOOR_Z[1]) / 2
    hy, hz = (DOOR_Y[1] - DOOR_Y[0]) / 2, (DOOR_Z[1] - DOOR_Z[0]) / 2
    outer = [[bm.verts.new((x, *p)) for p in f([(cy + a, cz + b) for a, b in rrect(hy + d, hz + d, 0.1 + d, 2)])]
             for d, x in DOOR_EDGE]
    inner = [[bm.verts.new((x, *p)) for p in f(offset(panel, d))] for d, x in MOULD]
    for rings in (outer, inner):
        m = len(rings[0])
        for r0, r1 in zip(rings, rings[1:]):
            for j in range(m):
                bm.faces.new((r0[j], r0[(j + 1) % m], r1[(j + 1) % m], r1[j]))
    bm.faces.new(outer[0])
    bm.faces.new(inner[-1])
    # the frame's face: the two outlines zipped by their angle about the panel's middle
    c = (-YC if sign > 0 else YC, (ZB + ZS) / 2)

    def walk(ring):
        ang = [math.atan2(v.co.z - c[1], v.co.y - c[0]) for v in ring]
        s = min(range(len(ring)), key=lambda i: ang[i])
        ring = ring[s:] + ring[:s]
        ang = ang[s:] + ang[:s]
        for i in range(1, len(ang)):
            while ang[i] < ang[i - 1]:
                ang[i] += 2 * math.pi
        return ring + ring[:1], ang + [ang[0] + 2 * math.pi]
    A, a = walk(outer[-1])
    B, b = walk(inner[0])
    i = j = 0
    while i < len(A) - 1 or j < len(B) - 1:
        if j >= len(B) - 1 or (i < len(A) - 1 and a[i + 1] - a[0] <= b[j + 1] - b[0]):
            tri = (A[i], A[i + 1], B[j])
            i += 1
        else:
            tri = (A[i], B[j + 1], B[j])
            j += 1
        if len(set(tri)) == 3:
            bm.faces.new(tri)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, "door", MAT)


# the spandrels over the arch, their carving raised from the frame
t_tip = math.pi / 2 + 0.47  # how far up the arch they reach
spandrel = clean([(YL - 0.05, ZS + 0.05)] + [(y, z + 0.05) for y, z in arch(ARCH_A + 0.05, ARCH_H, math.pi, t_tip, 12)]
                 + [(YL - 0.45, 73.95), (YL - 0.45, ZS + 0.9)])  # tapering into the stile
SPAN = [(0.0, DX1 - 0.02), (0.0, 12.9), (0.04, 12.95), (0.09, 12.96)]
# the scrolls in the panel's lower corners: cushions over the moulding's corners
ear = clean([(YL - 0.64, ZB - 0.1), (YL + 2.9, ZB - 0.1)]
            + [(YL - 0.64 + 3.54 * math.cos(t), ZB - 0.1 + 3.4 * math.sin(t))
               for t in (math.pi / 2 * k / 10 for k in range(11))])
EAR = [(0.0, 12.7), (0.12, 12.86), (0.38, 12.95), (0.8, 12.98)]

for sign in (-1, 1):
    f = (lambda poly: poly) if sign < 0 else (lambda poly: mirror(poly, 0.0))
    faced.append(door(sign))
    for poly in (spandrel, mirror(spandrel, YC)):
        faced.append(front(f(poly), SPAN, "spandrel"))
    for poly in (ear, mirror(ear, YC)):
        faced.append(front(f(poly), EAR, "ear"))

# the astragal over the meeting edges: a half round between fillets, its ends eased
sec = ([(0.55, 12.84), (-0.55, 12.84), (-0.55, 12.9), (-0.42, 12.93)]
       + [(0.3 * math.cos(math.radians(a)), 12.93 + 0.22 * math.sin(math.radians(a))) for a in range(180, -1, -20)]
       + [(0.42, 12.93), (0.55, 12.9)])
rings = []
for z, s in ((36.05, 0.55), (36.15, 1.0), (74.35, 1.0), (74.45, 0.55)):
    rings.append([Vector((12.84 + s * (x - 12.84), y, z)) for y, x in sec])
faced.append(loft(rings, "astragal"))

# the knobs: a rose, a neck, a domed head
KNOB = [(0.0, 12.83), (0.45, 12.83), (0.45, 12.88), (0.36, 12.93), (0.22, 12.98), (0.24, 13.06), (0.42, 13.14),
        (0.5, 13.24), (0.48, 13.34), (0.38, 13.42), (0.2, 13.46), (0.0, 13.47)]
for y in (-1.37, 1.37):
    bm = bmesh.new()
    kit.revolve(bm, KNOB, 10)
    bmesh.ops.transform(bm, matrix=Matrix.Translation((0, y, 55.8)) @ Matrix.Rotation(math.radians(90), 4, "Y"),
                        verts=bm.verts)
    faced.append(kit.mesh(bm, "knob", MAT))

# the original's legs and stretcher, kept: every loose piece but the body (the highest)
bm = bmesh.new()
bm.from_mesh(ctx.orig.data)
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the game's winding, as Blender's
key = lambda v: tuple(round(c, 3) for c in v.co)  # noqa: E731
same = defaultdict(list)
for v in bm.verts:
    same[key(v)].append(v)
top = max(bm.verts, key=lambda v: v.co.z)
body, todo = {top}, [top]
while todo:
    v = todo.pop()
    for w in [e.other_vert(v) for e in v.link_edges] + same[key(v)]:
        if w not in body:
            body.add(w)
            todo.append(w)
bmesh.ops.delete(bm, geom=list(body), context="VERTS")
legs = kit.mesh(bm, "legs", MAT)
# the normals read from the file came across the turn backwards; shade from the faces instead
kit.bpy.context.view_layer.objects.active = legs
kit.bpy.ops.mesh.customdata_custom_splitnormals_clear()

planes = kit.Planes(MAT)
# the case's wide faces are drawn with fewer texels than the legs, but every new face lies on
# or by the original face it should take its picture from, so none is passed over
planes.tris = [(pts, uvs, n, True) for pts, uvs, n, _ in planes.tris]
for ob in parts:
    kit.plane_uvs(ob, planes=planes)
for ob in faced:
    kit.plane_uvs(ob, planes=planes, pick=lambda c, n: (c, Vector((1, 0, 0))))
kit.finish(parts + faced + [legs], sharp=40)
