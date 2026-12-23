"""Build the stop sign (models/scenery/signs/stop) anew: the plate's corners rounded and its edges
eased front and back, the two bolts the picture paints at top and bottom real domed heads on
washers, their nuts on the back (the original is a sharp octagonal slab, its bolts only painted).

    Blender --background --python tools/blender/prop_stopsign.py -- tools/props/stop.json

Recipe: {"model": "models/scenery/signs/stop.mdl", "method": "build"}

Measured from the original: the plate faces +x, x -0.22 to 0.22, its flats 18.02 from the middle,
the picture laid flat on the face (u 0.5 + 0.02775 y, v 0.5 + 0.02775 z) and mirrored on the back
and round the edge (signbacka); the painted bolts at z 15.3 and -14.9.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
FRONT, BACK = "stop", "signbacka"
FLAT, T, CORNER, EASE = 18.02, 0.22, 0.9, 0.07  # the flats' distance, half the depth, corners, edges
K = 0.02775


def outline(flat, corner):
    """The octagon with its corners rounded, anticlockwise in (y, z), a point list."""
    pts = []
    rc = (flat - corner) / math.cos(math.radians(22.5))  # the corners' centres
    for i in range(8):
        a = 22.5 + 45 * i
        c = Vector((rc * math.cos(math.radians(a)), rc * math.sin(math.radians(a))))
        for k in range(4):
            b = math.radians(a - 22.5 + 45 * k / 3)
            pts.append(c + corner * Vector((math.cos(b), math.sin(b))))
    return pts


def plate():
    bm = bmesh.new()
    uvl = bm.loops.layers.uv.verify()
    # front face, its eased edge, the edge, the back's eased edge, the back
    rings = [(T, FLAT - EASE, FRONT), (T - EASE, FLAT, FRONT), (-T + EASE, FLAT, BACK), (-T, FLAT - EASE, BACK)]
    vs = [[bm.verts.new((x, p.x, p.y)) for p in outline(flat, CORNER - (FLAT - flat))] for x, flat, _ in rings]
    mats = {FRONT: 0, BACK: 1}
    faces = []
    for (r0, r1), (_, _, m0), (_, _, m1) in zip(zip(vs, vs[1:]), rings, rings[1:]):
        n = len(r0)
        for i in range(n):
            f = bm.faces.new((r0[i], r0[(i + 1) % n], r1[(i + 1) % n], r1[i]))
            faces.append((f, FRONT if m0 == m1 == FRONT else BACK))
    faces.append((bm.faces.new(list(reversed(vs[0]))), FRONT))
    faces.append((bm.faces.new(vs[-1]), BACK))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    for f, m in faces:
        f.material_index = mats[m]
        side = 1 if m == FRONT else -1
        for loop in f.loops:
            co = loop.vert.co
            loop[uvl].uv = (0.5 + side * K * co.y, 0.5 + K * co.z)
    ob = kit.mesh(bm, "plate", FRONT)
    ob.data.materials.append(kit.material(BACK))
    return ob


def bolts(x, sign, mat):
    """Domed heads on washers (sign +1, the face) or nuts on washers (-1, the back)."""
    bm = bmesh.new()
    for z in (15.3, -14.9):
        c = Vector((x, 0, z))
        ring = lambda r, d, s=10, a0=0.0: [c + Vector((sign * d, r * math.cos(a0 + 2 * math.pi * k / s), r * math.sin(a0 + 2 * math.pi * k / s)))
                                           for k in range(s)]
        rings = [ring(0.62, -0.02), ring(0.62, 0.06), ring(0.42, 0.08)]
        if sign > 0:
            rings += [ring(0.4, 0.14), ring(0.3, 0.24), ring(0.14, 0.29)]
        else:
            rings += [ring(0.36, 0.08, 6), ring(0.36, 0.34, 6), ring(0.16, 0.36, 6, 0.5), ring(0.16, 0.5, 6, 0.5)]
        vs = [[bm.verts.new(p) for p in r] for r in rings]
        for r0, r1 in zip(vs, vs[1:]):
            if len(r0) != len(r1):
                continue  # the washer's top and the nut's foot are separate pieces
            n = len(r0)
            for i in range(n):
                bm.faces.new((r0[i], r0[(i + 1) % n], r1[(i + 1) % n], r1[i]))
        bm.faces.new(vs[-1])
        if sign < 0:
            bm.faces.new(vs[2])  # the washer's top; the nut stands on it
    if sign < 0:
        bmesh.ops.reverse_faces(bm, faces=bm.faces)  # laid out toward +x, so turned for -x
    ob = kit.mesh(bm, "bolts", mat)
    kit.transfer_uvs(ob)
    return ob


kit.finish([plate(), bolts(T, 1, FRONT), bolts(-T, -1, BACK)], sharp=40)
