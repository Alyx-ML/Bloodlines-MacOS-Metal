"""Build the haven's table lamp (models/scenery/furniture/lampfancyhotel/lampfancyhotel) anew: the
painted vase turned smooth on a moulded foot; the brass collar over its mouth; the socket as a
shell with a rolled rim and a groove, on a nut, with its turn key on a stem; the bulb rounded;
the shade with a wall's thickness and a rolled binding round both edges (the original's is two
bare cones); and the brass harp the shade sits on, rising from a saddle under the socket round
the bulb to a washer and a turned finial, with three spokes out to the shade's top ring (the
original's shade hangs on nothing).

    Blender --background --python tools/blender/prop_lamp.py -- tools/props/lampfancyhotel.json

Recipe: {"model": "models/scenery/furniture/lampfancyhotel/lampfancyhotel.mdl", "method": "build"}

Measured from the original (all of it turned about z): the vase r 3.51 at z 0.62 swelling to
6.29 at 10.72 and closing to 3.04 at 17.29, the picture wrapped round it once (v 0.33 at 0
degrees, falling a full turn anticlockwise, the seam at 120) and laid up it a ninth of the
strip per ring; the foot r 3.49 to 3.67, z 0.15 to 0.94; the collar r 3.13 to 3.30, z 17.17 to
17.63, in the brass strip; the socket's nut r 0.68 at 17.59, its stem r 0.27, its shell r 0.9
from 18.45 to 19.86, its key r 0.74 to 1.55 at 120 degrees clockwise, z 18.99 to 19.29; the
bulb r 0.8 at 19.8 to 1.59 at 22.94, closed at 24.52; the shade's outer cone r 14.15 at 19.05
to 4.17 at 37.88 and its inner one 0.15 inside it, the strip laid up its slope (u 0.734 to
0.958) and wrapped 0.574 of v round it (v 0.576 at 0 degrees, the seam at 112.5). The vase,
foot, collar and shade keep those mappings; the socket, key and bulb take the nearest of the
original's (prop_kit.transfer_uvs); the harp, washer, finial and spokes take the brass strip.
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "lfh"


def turned(prof, sides, label, uv=None, a0=0.0):
    bm = bmesh.new()
    kit.revolve(bm, prof, sides, uv=uv, a0=a0)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, MAT)


def wrapped(piece, prof, v0, span, seam):
    """UVs for a turned part: u along the original's (r, z, u) piece, v round it from v0 at
    0 degrees falling by span a turn anticlockwise, the seam at seam degrees."""
    u_at = kit.along(piece)
    return dict(uv=lambda a, row: (u_at(*prof[row]), v0 - span * (a - 360 + seam) / 360), a0=seam)


def cord(path, radius, label, sides=6):
    """A round bar along a path, its frame carried along it without twisting."""
    bm = bmesh.new()
    t0 = (path[1] - path[0]).normalized()
    n = t0.cross(Vector((0, 0, 1)) if abs(t0.z) < 0.9 else Vector((1, 0, 0))).normalized()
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
    return kit.mesh(bm, label, MAT)


wrap, near, brass = [], [], []  # by how they are mapped

# the vase, eased between the original's rings
VASE = [(3.51, 0.62, 0.016), (4.07, 2.78, 0.104), (4.94, 5.72, 0.192), (5.62, 8.07, 0.281), (6.29, 10.72, 0.369),
        (6.14, 13.06, 0.457), (4.95, 14.92, 0.545), (3.08, 15.96, 0.634), (3.04, 17.29, 0.722)]
prof = [(0.0, 0.62)] + kit.chaikin([(r, z) for r, z, _ in VASE], 1) + [(0.0, 17.29)]
wrap.append(turned(prof, 28, "vase", **wrapped(VASE, prof, 0.33, 1.0, 120)))

# the foot: a bead over a cove, an ogee up to the vase
FOOT = [(3.49, 0.15, 1.514), (3.67, 0.58, 1.556), (3.09, 0.94, 1.591)]
prof = [(0.0, 0.15), (3.5, 0.15), (3.6, 0.2), (3.66, 0.3), (3.67, 0.42), (3.62, 0.52), (3.52, 0.58), (3.46, 0.64),
        (3.34, 0.7), (3.2, 0.8), (3.12, 0.88), (3.09, 0.94), (0.0, 0.94)]
wrap.append(turned(prof, 20, "foot", **wrapped(FOOT, prof, 0.599, 0.256, 180)))

# the collar: a rolled edge over the vase's mouth, a dish in to the socket's nut
COLLAR = [(3.13, 17.17, 1.74), (3.3, 17.42, 1.781), (2.78, 17.63, 1.816), (0.7, 17.66, 1.82)]
prof = [(0.0, 17.1), (2.95, 17.1), (3.13, 17.17), (3.25, 17.26), (3.3, 17.38), (3.27, 17.5), (3.14, 17.58),
        (2.78, 17.63), (1.6, 17.6), (0.7, 17.66), (0.0, 17.66)]
wrap.append(turned(prof, 20, "collar", **wrapped(COLLAR, prof, 0.265, 0.251, 180)))

# the socket: a nut, the stem, the shell with a groove and a rolled rim
prof = [(0.0, 17.59), (0.6, 17.59), (0.68, 17.62), (0.68, 17.68), (0.6, 17.71), (0.27, 17.73), (0.27, 18.17),
        (0.5, 18.22), (0.8, 18.36), (0.88, 18.47), (0.88, 18.95), (0.84, 19.0), (0.84, 19.08), (0.88, 19.13),
        (0.9, 19.7), (0.95, 19.76), (0.95, 19.84), (0.86, 19.87), (0.0, 19.87)]
near.append(turned(prof, 12, "socket"))

# the bulb: its cap in the socket, the glass swelling to a round crown
glass = kit.chaikin([(0.86, 21.0), (1.37, 22.15), (1.59, 22.94), (1.37, 23.73), (0.8, 24.31), (0.0, 24.52)], 1)
prof = [(0.0, 19.8), (0.78, 19.8), (0.78, 20.7), (0.83, 20.8)] + glass
near.append(turned(prof, 12, "bulb"))

# the key: a stem out of the shell, a paddle with its edges eased
key = Matrix.Rotation(math.radians(-120), 4, "Z")
near.append(cord([key @ Vector((0.8, 0, 19.14)), key @ Vector((1.25, 0, 19.14))], 0.06, "key"))
paddle = [(1.22 + 0.34 * (0.5 + 0.5 * math.cos(t)), 19.14 + 0.15 * math.sin(t)) for t in
          (2 * math.pi * k / 14 for k in range(14))]
rings = [[key @ Vector((d, e, z)) for d, z in paddle] for e in (-0.05, 0.05)]
bm = bmesh.new()
vs = [[bm.verts.new(p) for p in ring] for ring in rings]
for j in range(len(paddle)):
    bm.faces.new((vs[0][j], vs[0][(j + 1) % len(paddle)], vs[1][(j + 1) % len(paddle)], vs[1][j]))
bm.faces.new(vs[0])
bm.faces.new(list(reversed(vs[1])))
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
near.append(kit.mesh(bm, "key", MAT))

# the shade: the wall's middle line between the original's cones, a rolled binding round each
# edge; u up the slope as the original's, clamped onto the bindings
B0, B1 = Vector((14.02, 19.135)), Vector((4.13, 37.79))  # the wall's middle, foot and head
L = (B1 - B0).length
T = (B1 - B0) / L
N = Vector((T.y, -T.x))  # outward
HALF, BR = 0.075, 0.13


def arc(s, a0, a1, n):
    return [(s + BR * math.cos(math.radians(a0 + (a1 - a0) * k / n)), BR * math.sin(math.radians(a0 + (a1 - a0) * k / n)))
            for k in range(n + 1)]


loop = ([(0.25, HALF), (L - 0.25, HALF)] + arc(L - 0.12, 110, -110, 4) + [(L - 0.25, -HALF), (0.25, -HALF)]
        + arc(0.12, -110, -250, 4))
prof = [tuple(B0 + s * T + w * N) for s, w in loop] + [tuple(B0 + loop[0][0] * T + loop[0][1] * N)]
prof = [(r, z) for r, z in prof]
s_of = [s for s, _ in loop] + [loop[0][0]]
wrap.append(turned(prof, 36, "shade",
                   uv=lambda a, row: (0.734 + 0.224 * min(max(s_of[row] / L, 0.0), 1.0),
                                      0.576 - 0.574 * (a - 247.5) / 360), a0=112.5))

# the harp: a saddle under the socket, two arms round the bulb meeting under a washer, a
# finial over it, three spokes out to the shade's top ring; in the plane square to the key
harp = Matrix.Rotation(math.radians(-30), 4, "Z")
arm = [(1.05, 17.88), (1.45, 18.25), (2.05, 19.3), (2.32, 20.8), (2.35, 22.5), (2.35, 33.2), (2.22, 35.0),
       (1.8, 36.3), (1.15, 37.15), (0.5, 37.5), (0.0, 37.58)]
path = [harp @ Vector((-h, 0, z)) for h, z in arm] + [harp @ Vector((h, 0, z)) for h, z in reversed(arm[:-1])]
brass.append(cord(path, 0.07, "harp"))
brass.append(cord([harp @ Vector((-1.1, 0, 17.84)), harp @ Vector((1.1, 0, 17.84))], 0.09, "saddle"))
for k in range(3):
    spoke = Matrix.Rotation(math.radians(60 + 120 * k), 4, "Z")
    brass.append(cord([spoke @ Vector((0.35, 0, 37.62)), spoke @ Vector((4.02, 0, 37.68))], 0.05, "spoke", 4))
brass.append(turned([(0.0, 37.55), (0.45, 37.55), (0.48, 37.58), (0.48, 37.63), (0.45, 37.66), (0.0, 37.66)], 12,
                    "washer"))
brass.append(turned([(0.0, 37.66), (0.12, 37.66), (0.12, 37.86), (0.28, 37.9), (0.4, 38.02), (0.45, 38.2),
                     (0.4, 38.4), (0.26, 38.56), (0.12, 38.68), (0.0, 38.72)], 10, "finial"))

for ob in near:
    kit.transfer_uvs(ob)
for ob in brass:  # the brass strip's light half, lighter higher up
    uv = ob.data.uv_layers.active.data
    for loop_ in ob.data.loops:
        z = ob.data.vertices[loop_.vertex_index].co.z
        uv[loop_.index].uv = (0.8, 0.2 + 0.14 * min(max((z - 17.8) / 21.0, 0.0), 1.0))
kit.finish(wrap + near + brass, sharp=40)
