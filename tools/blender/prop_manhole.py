"""Build the street manhole (models/scenery/structural/santamonica/manhole) anew: the frame's top
with its outer edge rounded, a real gap sunk between it and the cover, the cover's edge rounded,
and the cover's tread as raised ribs on the lines the picture paints them, parted along the band
that carries the city's name (the original is one flat disc, its tread, gap and rim only painted).
What lies under the road, the collar and the cover's underside, is the original's.

    Blender --background --python tools/blender/prop_manhole.py -- tools/props/manhole.json

Recipe: {"model": "models/scenery/structural/santamonica/manhole.mdl", "method": "build"}

Measured from the original: the top a disc of r 31.82 at z -0.02, its picture laid flat on it and
turned 45 degrees (u 0.4305 + 0.00951 (y - x), v 0.7524 - 0.00552 (x + y)); the flange's side
down to -1.17. Read off the picture by radius: the cover's edge at r 27.4, the dark gap out to
29.4, the frame beyond. Read off it by its frequencies: two sets of ribs, 2.359 apart square to
(0.1, -0.412) and 2.366 apart square to (0.283, 0.314), where those dot the point to k + 0.337 and
k - 0.456; the name's band along 76.2 degrees through the middle, 2.8 wide, 17.5 each way.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "manhole"
SIDES = 48
COVER, TOP = 27.3, -0.06  # the cover's tread reaches to just inside its rounded edge
RIB_H, RIB_TOP, RIB_FOOT = 0.18, 0.22, 0.42  # the ribs' height, half widths at top and foot


def uv_top(x, y):
    return (0.4305 + 0.00951 * (y - x), 0.7524 - 0.00552 * (x + y))


# the top: the flange's side, the frame's rounded edge and top, the gap, the cover's rounded edge
prof = ([(31.82, -1.17), (31.82, -0.45), (31.76, -0.2), (31.6, -0.06), (31.4, -0.02), (29.62, -0.02),
         (29.42, -0.12), (29.4, -0.9), (27.62, -0.9), (27.6, -0.42), (27.55, -0.22), (27.42, -0.09),
         (COVER, TOP), (0.0, TOP)])
bm = bmesh.new()
kit.revolve(bm, prof, SIDES, uv=lambda a, row: uv_top(prof[row][0] * math.cos(math.radians(a)),
                                                      prof[row][0] * math.sin(math.radians(a))))
top = kit.mesh(bm, "top", MAT)  # wound outward as turned

# the tread: ribs along both sets of lines, clipped to the cover and parted at the name's band
SETS = [(Vector((0.1, -0.412)), 0.337), (Vector((0.283, 0.314)), -0.456)]
BAND = Vector((math.cos(math.radians(76.2)), math.sin(math.radians(76.2))))
BAND_HALF, BAND_LEN = 1.4, 17.5
R = COVER - 0.5


def clip_band(p, d, t0, t1):
    """The parts of p + t d (t0 to t1) lying outside the band, as (t0, t1) pairs."""
    n = Vector((-BAND.y, BAND.x))
    a, b = (p.dot(n), d.dot(n))  # across the band
    c, e = (p.dot(BAND), d.dot(BAND))  # along it
    lo, hi = -math.inf, math.inf
    for s0, ds, lim in ((a, b, BAND_HALF), (c, e, BAND_LEN)):
        if abs(ds) < 1e-9:
            if abs(s0) >= lim:
                return [(t0, t1)]
            continue
        u0, u1 = sorted(((-lim - s0) / ds, (lim - s0) / ds))
        lo, hi = max(lo, u0), min(hi, u1)
    if lo >= hi or hi <= t0 or lo >= t1:
        return [(t0, t1)]
    return [(s, e_) for s, e_ in ((t0, lo), (hi, t1)) if e_ - s > 0.6]


bm = bmesh.new()
uvl = bm.loops.layers.uv.verify()
for f, off in SETS:
    period = 1 / f.length
    n = f.normalized()  # across the ribs
    d = Vector((-n.y, n.x))  # along them
    k0 = math.ceil(-R / period - off)
    for k in range(k0, int(R / period - off) + 1):
        s = (k + off) * period  # the rib's line: p . n = s
        half = math.sqrt(max(R * R - s * s, 0.0))
        if half < 0.8:
            continue
        p = n * s
        for t0, t1 in clip_band(p, d, -half, half):
            sec = [(-RIB_FOOT, TOP - 0.02), (RIB_FOOT, TOP - 0.02), (RIB_TOP, TOP + RIB_H), (-RIB_TOP, TOP + RIB_H)]
            ends = []
            for t in (t0, t1):
                c = p + d * t
                ends.append([bm.verts.new((c.x + n.x * w, c.y + n.y * w, z)) for w, z in sec])
            a, b = ends
            for i in range(4):
                j = (i + 1) % 4
                bm.faces.new((a[i], a[j], b[j], b[i]))
            bm.faces.new(list(reversed(a)))
            bm.faces.new(b)
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
for face in bm.faces:
    for loop in face.loops:
        loop[uvl].uv = uv_top(loop.vert.co.x, loop.vert.co.y)
ribs = kit.mesh(bm, "ribs", MAT)

# under the road: the original's collar, flange underside and the cover's underside
bm = bmesh.new()
bm.from_mesh(ctx.sources[MAT].data)
bmesh.ops.delete(bm, geom=[f for f in bm.faces if max(v.co.z for v in f.verts) > -1.0], context="FACES")
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the game's winding, as Blender's
under = kit.mesh(bm, "under", MAT)
kit.bpy.context.view_layer.objects.active = under
kit.bpy.ops.mesh.customdata_custom_splitnormals_clear()

kit.finish([top, ribs, under], sharp=40)
