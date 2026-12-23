"""Build the haven's coffee table (models/scenery/furniture/coffeetable/coffeetable) anew: its
steel frame as square tubing with rounded corners, bent round smoothly where the original's
bends are, the round rails of the shelf, the shelf's slats as real bars resting on the rails
(the original's are flat planes with no thickness), and a rubber glide under each leg.

    Blender --background --python tools/blender/prop_coffeetable.py -- tools/props/coffeetable.json

Recipe: {"model": "models/scenery/furniture/coffeetable/coffeetable.mdl", "method": "build"}

Measured from the original: the top frame is a rounded rectangle of tube 1.83 wide and 1.93
tall (z 20.97 to 22.9, its outer edge at x 30.06 and y 15.1); each end is an upturned U of
tube 1.71 by 2.49 (x 30.06 to 31.77), its legs at y 13.82 standing from z 0.08, its top bar
level with the top frame's middle; the shelf's rails are round (radius 0.66, z 4.06), the long
ones at y 13.82, the short ones at x 30.98; twelve slats 1.24 wide every 5.02 across them. In
the haven the glass top is a separate brush (func_brush) set inside the top frame. Every face
takes the mapping of the original's face nearest it facing its way (prop_kit.plane_uvs).
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "coffeetable"
ZC = 21.935  # the top frame's and the end bars' middle


def section(w, h, r, seg=3):
    """A rounded rectangle about its middle: w along a, h along b, as (a, b) points."""
    pts = []
    for ca, cb, a0 in ((w / 2 - r, h / 2 - r, 0), (-w / 2 + r, h / 2 - r, 90),
                       (-w / 2 + r, -h / 2 + r, 180), (w / 2 - r, -h / 2 + r, 270)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((ca + r * math.cos(a), cb + r * math.sin(a)))
    return pts


def sweep(path, fixed, prof, closed, label):
    """A tube along a path lying in a plane: the section's a axis is fixed (across the
    plane), its b axis the path's sideways direction in the plane."""
    bm = bmesh.new()
    n = len(path)
    rings = []
    for i in range(n):
        if closed:
            tang = (path[(i + 1) % n] - path[i - 1]).normalized()
        else:
            tang = (path[min(i + 1, n - 1)] - path[max(i - 1, 0)]).normalized()
        side = tang.cross(fixed).normalized()
        rings.append([bm.verts.new(path[i] + fixed * a + side * b) for a, b in prof])
    m = len(prof)
    for i in range(n if closed else n - 1):
        r0, r1 = rings[i], rings[(i + 1) % n]
        for j in range(m):
            bm.faces.new((r0[j], r0[(j + 1) % m], r1[(j + 1) % m], r1[j]))
    if not closed:
        bm.faces.new(rings[0])
        bm.faces.new(list(reversed(rings[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, MAT)


def arc(cx, cy, r, a0, a1, seg):
    return [(cx + r * math.cos(math.radians(a0 + (a1 - a0) * k / seg)),
             cy + r * math.sin(math.radians(a0 + (a1 - a0) * k / seg))) for k in range(seg + 1)]


parts = []

# the top frame: a rounded rectangle, its middle line 0.915 in from the outer edge
HX, HY, R = 30.06 - 0.915, 15.1 - 0.915, 1.9
loop = (arc(HX - R, HY - R, R, 0, 90, 5) + arc(-HX + R, HY - R, R, 90, 180, 5)
        + arc(-HX + R, -HY + R, R, 180, 270, 5) + arc(HX - R, -HY + R, R, 270, 360, 5))
path = [Vector((x, y, ZC)) for x, y in loop]
path = [p for i, p in enumerate(path) if (p - path[i - 1]).length > 1e-4]  # the arcs' shared ends once
parts.append(sweep(path, Vector((0, 0, 1)), section(1.93, 1.83, 0.25, 2), True, "top"))

# the ends: upturned U's, legs at y 13.82, bends of radius 1.75 into the top bar
LY, BR = 13.815, 1.75
for x in (30.915, -30.915):
    pts = ([(-LY, 0.08)] + arc(-LY + BR, ZC - BR, BR, 180, 90, 6) + arc(LY - BR, ZC - BR, BR, 90, 0, 6)
           + [(LY, 0.08)])
    path = [Vector((x, y, z)) for y, z in pts]
    parts.append(sweep(path, Vector((1, 0, 0)), section(1.71, 2.49, 0.25, 2), False, "end"))

# the shelf's rails, round
RR, RZ = 0.665, 4.055
for y in (13.82, -13.82):
    parts.append(sweep([Vector((-30.78, y, RZ)), Vector((30.78, y, RZ))], Vector((0, 0, 1)),
                       [(RR * math.cos(a), RR * math.sin(a)) for a in (2 * math.pi * k / 10 for k in range(10))],
                       False, "rail"))
for x in (30.98, -30.98):
    parts.append(sweep([Vector((x, -13.51, RZ)), Vector((x, 13.51, RZ))], Vector((0, 0, 1)),
                       [(RR * math.cos(a), RR * math.sin(a)) for a in (2 * math.pi * k / 10 for k in range(10))],
                       False, "rail"))

# the slats: bars lying on the long rails (sunk 0.06 into them), their ends' edges eased
for k in range(12):
    x = -25.13 + 5.0155 * k
    zc = RZ + RR - 0.06 + 0.11
    slat = sweep([Vector((x, -14.1, zc)), Vector((x, 14.1, zc))], Vector((0, 0, 1)), section(0.22, 1.24, 0.08, 1),
                 False, "slat")
    bm = bmesh.new()
    bm.from_mesh(slat.data)
    ends = [e for e in bm.edges if all(abs(abs(v.co.y) - 14.1) < 1e-3 for v in e.verts)]
    bmesh.ops.bevel(bm, geom=ends, offset=0.06, segments=1, affect="EDGES", clamp_overlap=True)
    bm.to_mesh(slat.data)
    bm.free()
    parts.append(slat)

# a rubber glide under each leg
for x in (30.915, -30.915):
    for y in (LY, -LY):
        bm = bmesh.new()
        for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
            v.co = Vector((x + (0.75 if v.co.x > 0 else -0.75), y + (1.15 if v.co.y > 0 else -1.15),
                           0.0 if v.co.z < 0 else 0.3))
        bmesh.ops.bevel(bm, geom=list(bm.edges), offset=0.08, segments=1, profile=0.5, affect="EDGES",
                        clamp_overlap=True)
        parts.append(kit.mesh(bm, "glide", MAT))

planes = kit.Planes(MAT)
for ob in parts:
    kit.plane_uvs(ob, planes=planes)
kit.finish(parts, sharp=40)
