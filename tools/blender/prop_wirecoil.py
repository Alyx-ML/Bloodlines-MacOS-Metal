"""Build the barbed-wire coil (models/scenery/street/barbedwire/barbedwire) anew: the wire a real
helix, eight turns where the picture paints it, with its barbs standing off it as four points
each where the picture paints them (the original is a sixteen-sided tube, the wire only a
see-through picture on it).

    Blender --background --python tools/blender/prop_wirecoil.py -- tools/props/barbedwire.json

Recipe: {"model": "models/scenery/street/barbedwire/barbedwire.mdl", "method": "build"}

Measured from the original: the tube about y, its middle at z -0.215, the flats 15.3 to 15.5 out,
y 76.98 to -76.86 over v 0.004 to 7.986 (19.274 a tile), u once round from the top (0 at +z,
0.25 at -x, 0.5 at -z, 0.75 at +x). Read off the picture's alpha: the wire's middle runs
u from 0.996 to -0.002 down each tile (f the place in it, TRACE), once round a tile; the barbs at f 0.685
and 0.325. Every point of the new wire takes the picture's texel on its own middle, so the
see-through picture never cuts holes in it.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "barbedwireb"
R, ZC = 15.4, -0.215
V0, V1, PER = 0.004, 7.986, 19.274
N = 40  # pieces a turn
WIRE, SIDES = 0.22, 4
BARB, BARB_R = 1.1, 0.09


# the wire's middle read off the picture down a tile (f, u), the barbs' rows left out
TRACE = [(0.0, 0.9961), (0.0625, 0.9277), (0.125, 0.8652), (0.1875, 0.8047), (0.25, 0.7471), (0.4375, 0.5518),
         (0.5, 0.4863), (0.5625, 0.4219), (0.8125, 0.1855), (0.875, 0.1172), (0.9375, 0.043), (1.0, -0.002)]


def u_wire(f):
    for (f0, u0), (f1, u1) in zip(TRACE, TRACE[1:]):
        if f <= f1:
            return u0 + (u1 - u0) * (f - f0) / (f1 - f0)
    return TRACE[-1][1]


def at(v):
    """The wire's middle at v along the coil."""
    a = 2 * math.pi * (0.985 - v - 0.5)
    return Vector((R * math.sin(a), 76.98 - PER * (v - V0), ZC - R * math.cos(a)))


bm = bmesh.new()
uvl = bm.loops.layers.uv.verify()
steps = [V0] + [k / N for k in range(1, int(V1 * N) + 1) if V0 < k / N < V1] + [V1]
rings = []
for i, v in enumerate(steps):
    p = at(v)
    t = (at(min(v + 0.002, V1)) - at(max(v - 0.002, V0))).normalized()
    n = (Vector((0, 1, 0)).cross(t)).normalized()
    if n.length < 0.5:
        n = Vector((1, 0, 0))
    b = t.cross(n)
    rings.append([bm.verts.new(p + WIRE * (n * math.cos(2 * math.pi * (k + 0.5) / SIDES)
                                         + b * math.sin(2 * math.pi * (k + 0.5) / SIDES))) for k in range(SIDES)])
for i in range(len(steps) - 1):
    tile = math.floor(0.5 * (steps[i] + steps[i + 1]))
    uv = [(u_wire(steps[j] - tile), steps[j] - tile) for j in (i, i + 1)]
    for k in range(SIDES):
        m = (k + 1) % SIDES
        f = bm.faces.new((rings[i][k], rings[i][m], rings[i + 1][m], rings[i + 1][k]))
        for loop in f.loops:
            loop[uvl].uv = uv[0] if loop.vert in rings[i] else uv[1]
for ring, v in ((rings[0], steps[0]), (rings[-1], steps[-1])):
    f = bm.faces.new(ring)
    tile = min(math.floor(v), 7)
    for loop in f.loops:
        loop[uvl].uv = (u_wire(v - tile), v - tile)
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)

# the barbs: two short wires crossing the strand, pointed at both ends
for tile in range(8):
    for fb in (0.325, 0.685):
        v = tile + fb
        if not V0 < v < V1:
            continue
        p = at(v)
        t = (at(v + 0.002) - at(v - 0.002)).normalized()
        n = Vector((0, 1, 0)).cross(t).normalized()
        b = t.cross(n)
        for d in ((n + b).normalized(), (n - b).normalized()):
            e1 = t
            e2 = d.cross(t)
            mid = [bm.verts.new(p + BARB_R * (e1 * math.cos(2 * math.pi * k / 3) + e2 * math.sin(2 * math.pi * k / 3)))
                   for k in range(3)]
            tips = [bm.verts.new(p + d * BARB), bm.verts.new(p - d * BARB)]
            fs = []
            for k in range(3):
                m = (k + 1) % 3
                fs.append(bm.faces.new((mid[k], mid[m], tips[0])))
                fs.append(bm.faces.new((mid[m], mid[k], tips[1])))
            for f in fs:
                if f.normal.dot(f.calc_center_median() - p) < 0:
                    f.normal_flip()
                for loop in f.loops:
                    loop[uvl].uv = (u_wire(fb), fb)

wire = kit.mesh(bm, "wire", MAT)
kit.finish([wire], sharp=100)
