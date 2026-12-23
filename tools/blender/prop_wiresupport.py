"""Build the fence post with its barbed-wire arm (models/scenery/street/barbedwire/
barbedwiresupport) anew: the post a round pipe, the cast cap sleeved over its top with a bead
round its foot and a set screw in its side, the arm rising from it tapered with eased edges and
three notches in its top edge where the strands sit (the original is an eight-sided post, an
eight-sided cap and a plain tapered bar).

    Blender --background --python tools/blender/prop_wiresupport.py -- tools/props/barbedwiresupport.json

Recipe: {"model": "models/scenery/street/barbedwire/barbedwiresupport.mdl", "method": "build"}

Measured from the original: the post r 2.42 about (-0.04, -4.28) from z -88.85; the cap from
53.22 to 59.49; the arm from (x -1.61 to 1.42, y -6.22 to -2.34) at z 59.49 to (x -0.4 to 0.19,
y 4.95 to 6.58) at 88.74.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "galvanizeda"
PC = Vector((-0.04, -4.28, 0.0))


def turned(label, prof, sides, at, axis=None, a0=0.0):
    bm = bmesh.new()
    kit.revolve(bm, prof, sides, a0=a0)
    if axis is not None:
        rot = Vector((0, 0, 1)).rotation_difference(axis).to_matrix()
        bmesh.ops.rotate(bm, verts=bm.verts, cent=(0, 0, 0), matrix=rot)
    bmesh.ops.translate(bm, verts=bm.verts, vec=at)
    bm.loops.layers.uv.verify()
    ob = kit.mesh(bm, label, MAT)
    kit.plane_uvs(ob)
    return ob


parts = [
    # the post, its top hidden in the cap
    turned("post", [(2.42, -88.85), (2.42, 51.5)], 12, PC),
    # the cap: its foot's lip and bead, the sleeve, the shoulder rolling over into the arm's root
    turned("cap", [(2.42, 50.6), (2.62, 50.6), (2.98, 50.8), (3.18, 51.2), (3.18, 51.6), (3.0, 51.95), (2.95, 56.4),
                   (2.82, 57.4), (2.5, 58.4), (1.9, 59.1), (0.0, 59.4)], 16, PC),
    # the set screw in the cap's back
    turned("set screw", [(0.0, 0.0), (0.72, 0.0), (0.72, 0.5), (0.55, 0.62), (0.0, 0.64)], 6,
           PC + Vector((0, -2.92, 54.2)), axis=Vector((0, -1, 0)), a0=30),
]

# the arm: rows along it, its section eased at the corners, the top edge notched for the strands
A = Vector((-0.1, -4.28, 58.6))
B = Vector((-0.1, 5.77, 88.74))
d = (B - A).normalized()
X = Vector((1, 0, 0))
N = d.cross(X).normalized()  # across the arm, toward its top (inner) edge
if N.z < 0:
    N = -N
W0, W1 = 1.52, 0.3  # half its width across x, root and tip
D0, D1 = 1.94, 0.82  # half its depth, root and tip
CH = 0.18
rows = [(0.0, 0.0)]
for s in (0.36, 0.62, 0.88):
    rows += [(s - 0.035, 0.0), (s, 0.55), (s + 0.012, 0.55), (s + 0.03, 0.0)]
rows += [(0.985, 0.0), (1.0, -0.15)]
bm = bmesh.new()
ring = []
for s, notch in rows:
    w = W0 + (W1 - W0) * s
    dd = D0 + (D1 - D0) * s
    if notch < 0:  # the tip's edge eased
        w, dd = w - 0.15, dd - 0.15
    top = dd - notch
    c = A + (B - A) * s
    sec = [(-w + CH, -dd), (w - CH, -dd), (w, -dd + CH), (w, top - CH), (w - CH, top), (-w + CH, top), (-w, top - CH),
           (-w, -dd + CH)]
    ring.append([bm.verts.new(c + X * px + N * py) for px, py in sec])
for r0, r1 in zip(ring, ring[1:]):
    for k in range(8):
        m = (k + 1) % 8
        bm.faces.new((r0[k], r0[m], r1[m], r1[k]))
bm.faces.new(list(reversed(ring[0])))
bm.faces.new(ring[-1])
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
bm.loops.layers.uv.verify()
arm = kit.mesh(bm, "arm", MAT)
kit.plane_uvs(arm)
parts.append(arm)

kit.finish(parts, sharp=40)
