"""Build the street trash can's lid (models/scenery/street/trashcan1/trashcan1_lid) anew: a
shallow dome in two raised tiers where the texture paints its rings, a rolled edge and a
strap handle with rounded edges.

    Blender --background --python tools/blender/prop_trashlid.py -- tools/props/trashcan1_lid.json

Recipe: {"model": "models/scenery/street/trashcan1/trashcan1_lid.mdl", "method": "build"}

The original is a cone from radius 12.572 at z 0.063 (its flat underside) to its peak at
z 3.586, mapped from above (u 0.5 + 0.0402 y, v 0.5 - 0.0402 x), with a box handle across it
(y -1.15 to 1.09, its feet at x 3.4 to 4.27, its grip at z 4.34 to 5.03) mapped onto the
texture's corner from 0.012 to 0.215. The texture's rings are at radius 8.7 and 6.0, so the
tiers step up there. The top keeps the mapping from above, the handle the corner patch, and
the underside the nearest UVs of the original's.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
LID = "trashcanlid_clr"
K = 0.0402
SIDES = 40


def cone_z(r):  # the original's top
    return 3.586 - r * (3.586 - 2.3) / 11.886


STEP = 0.22
top = [(12.30, 0.063), (12.58, 0.18), (12.68, 0.50), (12.55, 0.95), (12.20, 1.90), (11.886, 2.30),
       (8.85, cone_z(8.85)), (8.62, cone_z(8.62) + STEP), (6.15, cone_z(6.15) + STEP),
       (5.92, cone_z(5.92) + 2 * STEP), (3.0, cone_z(3.0) + 2 * STEP + 0.05), (0, cone_z(0) + 2 * STEP + 0.08)]
bm = bmesh.new()
kit.revolve(bm, top, SIDES, uv=lambda a, row: (0.5 + K * top[row][0] * math.sin(math.radians(a)),
                                               0.5 - K * top[row][0] * math.cos(math.radians(a))))
dome = kit.mesh(bm, "top", LID)
bm = bmesh.new()
kit.revolve(bm, [(0, 0.063), (12.30, 0.063)], SIDES)
under = kit.mesh(bm, "under", LID)
kit.transfer_uvs(under)

# the handle: a strap 2.24 wide along a path over the top, its section a rounded rectangle
W, T, RC = 2.24, 0.62, 0.22  # width (y), thickness, the section's corner radius
YC = (-1.15 + 1.09) / 2
path = [(-4.0, 2.7), (-3.55, 3.9), (-3.05, 4.62), (-2.4, 4.72), (2.4, 4.72), (3.05, 4.62), (3.55, 3.9), (4.0, 2.7)]
section = []
for cx, cy, a0 in ((W / 2 - RC, T / 2 - RC, 0), (-W / 2 + RC, T / 2 - RC, 90),
                   (-W / 2 + RC, -T / 2 + RC, 180), (W / 2 - RC, -T / 2 + RC, 270)):
    for s in range(3):
        a = math.radians(a0 + 45 * s)
        section.append((cx + RC * math.cos(a), cy + RC * math.sin(a)))
bm = bmesh.new()
uvl = bm.loops.layers.uv.verify()
lengths = [0.0]
for (x0, z0), (x1, z1) in zip(path, path[1:]):
    lengths.append(lengths[-1] + math.hypot(x1 - x0, z1 - z0))
rings = []
for i, (x, z) in enumerate(path):
    # the section's "up" is the path's normal in the xz plane, averaged at the bends
    d = Vector((0, 0, 0))
    if i > 0:
        d += Vector((x - path[i - 1][0], 0, z - path[i - 1][1])).normalized()
    if i < len(path) - 1:
        d += Vector((path[i + 1][0] - x, 0, path[i + 1][1] - z)).normalized()
    d.normalize()
    up = Vector((-d.z, 0, d.x))
    rings.append([bm.verts.new(Vector((x, YC, z)) + Vector((0, sy, 0)) + up * sz) for sy, sz in section])
ns = len(section)
perim = [0.0]
for (a, b), (c, e) in zip(section, section[1:] + section[:1]):
    perim.append(perim[-1] + math.hypot(c - a, e - b))
for i in range(len(path) - 1):
    for j in range(ns):
        jj = (j + 1) % ns
        f = bm.faces.new((rings[i][j], rings[i + 1][j], rings[i + 1][jj], rings[i][jj]))
        for loop, (pi, sj) in zip(f.loops, ((i, j), (i + 1, j), (i + 1, j + 1), (i, j + 1))):
            loop[uvl].uv = (0.012 + 0.203 * lengths[pi] / lengths[-1], 0.012 + 0.203 * perim[sj] / perim[-1])
for ring in (rings[0], list(reversed(rings[-1]))):  # the feet, sunk into the top
    f = bm.faces.new(ring)
    for loop in f.loops:
        loop[uvl].uv = (0.1, 0.1)
handle = kit.mesh(bm, "handle", LID)
kit.finish([dome, under, handle], orient=False)
