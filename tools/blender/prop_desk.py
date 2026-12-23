"""Build the haven's desk (models/scenery/furniture/desk_executive/desk_executive) anew: the top
with a moulded edge (a cove and a round under a rounded lip, where the original has flat
facets), the plinth with a shadow gap at the floor and a moulding along its top, the drawer
fronts with eased edges, a moulded frame and a sunk panel, brass bail pulls on oval roses,
the two columns at the back corners turned (base, swelling shaft, collar, capital), and raised
panels on the back of the pedestals and the knee panel.

    Blender --background --python tools/blender/prop_desk.py -- tools/props/desk_executive.json

Recipe: {"model": "models/scenery/furniture/desk_executive/desk_executive.mdl", "method": "build"}

Measured from the original (the drawers face +x): top x -21.9 to 19.7, y -44.62 to 45.93,
z 30.5 to 34.92, its edge upright to 33.1, in 0.48 at 33.84, out again at 34.42, in 0.2 at the
top; plinth the same plan less the knee (x -5.73 to 19.7, y -14.38 to 15.69), z 0 to 3.54 and
in 0.41 by 4.22; pedestals x -13.15 to 17.73, y -42.48 to -17.88 and 19.01 to 43.64, z 4.14 to
30.7, each with a block behind it (to x -19.59, y -35.64 to -17.88 and 19.01 to 37.25) whose
back carries a raised panel out to x -20.14; columns about (-16.66, -39.07) and (-16.66, 40.6),
z 3.91 to 30.81, narrowing to 17.36 and full again by 19.03; three drawers a side, fronts
x 17.57 to 18.84; bail pulls 4.5 wide on posts 3.9 apart, out to x 19.32; the knee panel
x -11.49 to -9.38, the knee's ceiling z 26.4 to 26.93. Faces take the mapping of the original's
face nearest them facing their way (prop_kit.plane_uvs).
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
WOOD, DRAWER, BRASS = "exec_desk", "drawer", "handles"


def rrect(hx, hy, r, seg=2):
    """A rounded rectangle about its middle, anticlockwise, as (a, b) points."""
    r = max(min(r, hx - 1e-3, hy - 1e-3), 0.01)
    pts = []
    for ca, cb, a0 in ((hx - r, hy - r, 0), (-hx + r, hy - r, 90), (-hx + r, -hy + r, 180), (hx - r, -hy + r, 270)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((ca + r * math.cos(a), cb + r * math.sin(a)))
    return pts


def loft(rings, label, mat, caps=True):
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
    return kit.mesh(bm, label, mat)


def moulded(lo, hi, r, profile, label, mat, axis=2):
    """A box moulded round its sides: profile is (outset from the box's sides, height along
    axis) points from one cap to the other, an outset either one number or one for each of
    the two other axes; lo and hi are the box's corners."""
    c = [(lo[i] + hi[i]) / 2 for i in range(3)]
    a, b = [i for i in range(3) if i != axis]
    rings = []
    for d, h in profile:
        da, db = d if isinstance(d, tuple) else (d, d)
        ring = []
        for p, q in rrect((hi[a] - lo[a]) / 2 + da, (hi[b] - lo[b]) / 2 + db, r + min(da, db)):
            v = [0.0, 0.0, 0.0]
            v[a], v[b], v[axis] = c[a] + p, c[b] + q, h
            ring.append(Vector(v))
        rings.append(ring)
    return loft(rings, label, mat)


def outline(poly, profile, label, mat):
    """A plan of upright and level sides moulded round its edge: poly anticlockwise, profile
    (outset, height) points from the underside to the top."""
    n = len(poly)
    rings = []
    for d, z in profile:
        ring = []
        for i in range(n):
            p0, p1, p2 = (Vector(poly[i - 1]), Vector(poly[i]), Vector(poly[(i + 1) % n]))
            e1, e2 = (p1 - p0).normalized(), (p2 - p1).normalized()
            n1, n2 = Vector((e1.y, -e1.x)), Vector((e2.y, -e2.x))
            q = p1 + d * (n1 + n2)  # square corners: out along both sides' normals
            ring.append(Vector((q.x, q.y, z)))
        rings.append(ring)
    return loft(rings, label, mat)


def block(lo, hi, bevel, label, mat=WOOD):
    bm = bmesh.new()
    for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
        v.co = Vector(tuple(lo[i] if v.co[i] < 0 else hi[i] for i in range(3)))
    bmesh.ops.bevel(bm, geom=list(bm.edges), offset=bevel, segments=1, profile=0.5, affect="EDGES",
                    clamp_overlap=True)
    return kit.mesh(bm, label, mat)


def cord(path, radius, label, mat, sides=6):
    """A round bar along a path, its frame carried along it without twisting."""
    bm = bmesh.new()
    n = (path[1] - path[0]).normalized().cross(Vector((0, 0, 1))).normalized()
    rings = []
    for i, p in enumerate(path):
        t = (path[min(i + 1, len(path) - 1)] - path[max(i - 1, 0)]).normalized()
        n = (n - t * n.dot(t)).normalized()
        b = t.cross(n)
        rings.append([bm.verts.new(p + radius * (math.cos(a) * n + math.sin(a) * b))
                      for a in (2 * math.pi * k / sides for k in range(sides))])
    for r0, r1 in zip(rings, rings[1:]):
        for j in range(sides):
            bm.faces.new((r0[j], r0[(j + 1) % sides], r1[(j + 1) % sides], r1[j]))
    bm.faces.new(rings[0])
    bm.faces.new(list(reversed(rings[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


def turned(profile, sides, matrix, label, mat):
    bm = bmesh.new()
    kit.revolve(bm, profile, sides)
    bmesh.ops.transform(bm, matrix=matrix, verts=bm.verts)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


wood, drawers, brass = [], [], []

# the top: a round under the lip's foot, a cove, a round back out, the lip rounded onto the top
TOP = [(-1.5, 30.5), (-0.08, 30.5), (0.0, 30.58), (0.0, 33.05), (-0.12, 33.24), (-0.3, 33.5), (-0.44, 33.72),
       (-0.48, 33.86), (-0.42, 34.04), (-0.24, 34.24), (-0.05, 34.4), (0.0, 34.52), (0.0, 34.68), (-0.05, 34.84),
       (-0.2, 34.92), (-1.5, 34.92)]
wood.append(moulded((-21.9, -44.62, 0), (19.7, 45.93, 0), 0.3, TOP, "top", WOOD))

# the plinth: a shadow gap at the floor, upright, an ogee to its top
PLAN = [(-21.9, -44.62), (19.7, -44.62), (19.7, -14.38), (-5.73, -14.38), (-5.73, 15.69), (19.7, 15.69),
        (19.7, 45.93), (-21.9, 45.93)]
PLINTH = [(-1.5, -0.01), (-0.16, -0.01), (-0.16, 0.32), (0.0, 0.36), (0.0, 3.1), (-0.06, 3.32), (-0.18, 3.5),
          (-0.3, 3.62), (-0.36, 3.8), (-0.39, 4.02), (-0.41, 4.22), (-1.5, 4.22)]
wood.append(outline(PLAN, PLINTH, "plinth", WOOD))

# the pedestals, the blocks behind them and the knee panel
PED = ((-42.48, -17.88), (19.01, 43.64))
for y0, y1 in PED:
    wood.append(block((-13.15, y0, 4.14), (17.73, y1, 30.7), 0.12, "pedestal"))
BACK = ((-35.64, -17.88), (19.01, 37.25))
for y0, y1 in BACK:
    wood.append(block((-19.59, y0, 4.14), (-13.0, y1, 30.7), 0.1, "pedestal"))
wood.append(block((-11.49, -17.88, 4.14), (-9.38, 19.01, 30.7), 0.08, "knee"))
wood.append(block((-10.21, -18.25, 26.4), (16.18, 19.38, 26.93), 0.08, "knee"))

# raised panels: a frame with its edge eased, a small step, the field's bevel rising to it
PANEL = [((0, 0), 0.0), ((0, 0), -0.05), ((-0.06, -0.06), -0.11), ((-0.7, -0.5), -0.11), ((-0.76, -0.56), -0.05),
         ((-0.88, -0.68), -0.05), ((-0.96, -0.76), -0.14), ((-1.5, -0.98), -0.45), ((-1.57, -1.03), -0.52),
         ((-1.65, -1.11), -0.55)]
for y0, y1 in BACK:
    wood.append(moulded((0, y0, 4.14), (0, y1, 30.7), 0.05, [(d, -19.55 + h) for d, h in PANEL], "panel", WOOD,
                        axis=0))
wood.append(moulded((0, -17.88, 4.14), (0, 19.01, 30.7), 0.05, [(d, -11.45 + h) for d, h in PANEL], "panel", WOOD,
                    axis=0))

# the columns: a plinth disc, a torus and scotia, the shaft swelling below and narrowing to a
# collar, the upper shaft, a capital
COLUMN = [(0.0, 3.91), (1.72, 3.91), (1.72, 4.5), (1.8, 4.62), (1.84, 4.85), (1.78, 5.08), (1.62, 5.2),
          (1.56, 5.45), (1.6, 5.7), (1.66, 7.7), (1.6, 11.5), (1.48, 15.5), (1.44, 17.0), (1.52, 17.25),
          (1.7, 17.45), (1.75, 17.75), (1.7, 18.05), (1.56, 18.3), (1.6, 18.6), (1.66, 19.03), (1.66, 29.4),
          (1.62, 29.6), (1.7, 29.85), (1.75, 30.15), (1.75, 30.81), (0.0, 30.81)]
for y in (-39.07, 40.6):
    wood.append(turned(COLUMN, 12, Matrix.Translation((-16.66, y, 0)), "column", WOOD))

# the drawer fronts: proud of the pedestals, edges eased, a moulded frame round a sunk panel
FRONT = [(0.0, 17.6), (0.0, 18.04), (-0.06, 18.11), (-0.2, 18.4), (-0.34, 18.62), (-0.42, 18.74), (-0.5, 18.82),
         (-0.58, 18.84), (-1.2, 18.84), (-1.27, 18.79), (-1.33, 18.66), (-1.4, 18.58), (-1.48, 18.56)]
ZS = ((8.16, 14.59), (15.29, 21.73), (22.59, 29.03))
YS = ((-41.74, -19.01), (19.83, 42.57))
for y0, y1 in YS:
    for z0, z1 in ZS:
        drawers.append(moulded((0, y0, z0), (0, y1, z1), 0.12, FRONT, "drawer", DRAWER, axis=0))

# bail pulls: oval roses, posts, the bail bowed out between them
ROSE = [(0.0, 18.5), (0.42, 18.5), (0.42, 18.56), (0.38, 18.64), (0.28, 18.7), (0.16, 18.72), (0.15, 18.95),
        (0.2, 19.0), (0.16, 19.05), (0.0, 19.07)]
TURN = Matrix.Rotation(math.radians(90), 4, "Y")  # the profile's z onto x
for yc in (-30.32, 31.255):
    for z0, z1 in ZS:
        zc = (z0 + z1) / 2 + 0.235
        for dy in (-1.955, 1.955):
            m = Matrix.Translation((0, yc + dy, zc)) @ TURN @ Matrix.Diagonal((1.0, 0.7, 1.0, 1.0))
            brass.append(turned(ROSE, 8, m, "rose", BRASS))
        path = [Vector((18.97, yc - 1.955, zc)), Vector((19.1, yc - 1.88, zc))]
        for k in range(1, 8):
            t = k / 8
            path.append(Vector((19.1 + 0.16 * math.sin(math.pi * t), yc - 1.88 + 3.76 * t, zc - 0.05 * math.sin(math.pi * t))))
        path += [Vector((19.1, yc + 1.88, zc)), Vector((18.97, yc + 1.955, zc))]
        brass.append(cord(path, 0.13, "bail", BRASS))

for parts, mat in ((wood, WOOD), (drawers, DRAWER), (brass, BRASS)):
    planes = kit.Planes(mat)
    planes.tris = [(pts, uvs, n, True) for pts, uvs, n, _ in planes.tris]  # every new face lies by its own
    for ob in parts:
        kit.plane_uvs(ob, planes=planes)
kit.finish(wood + drawers + brass, sharp=40)
