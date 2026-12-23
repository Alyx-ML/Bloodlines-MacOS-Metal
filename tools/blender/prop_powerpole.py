"""Build the wooden power pole (models/scenery/street/powerpole) anew: the pole round and tapered
with its top cut and weathered, the two crossarms with their edges chamfered, each held by a
through-bolt (square washer and hex head on the arm, washer, nut and the bolt's end on the far
side of the pole) and a pair of flat steel braces down to a lag bolt in the pole; the insulators
turned porcelain with a hollow skirt, a drip lip and the tie-wire groove where the picture paints
it, each on a steel pin with a shoulder, a washer on the arm and a nut under it (the original is
a twelve-sided pole, two plain boxes and eight-sided spools on six-sided sticks).

    Blender --background --python tools/blender/prop_powerpole.py -- tools/props/powerpole.json

Recipe: {"model": "models/scenery/street/powerpole/powerpole.mdl", "method": "build"}

Measured from the original: the pole about (-0.08, 0.01) from z -201.04 (r 8.02) to 239.93
(r 4.92), its picture once round (u) and four times up (v 0.002 to 3.998), the top laid flat
(u 0.1 + 0.0203 dy, v 0.1 - 0.0203 dx). The arms: y -9.54 to -5.37, z 134.87 to 142.92, x -48.33
to 48.79, and y 4.72 to 8.89, z 202.83 to 210.88, x -47.78 to 49.35. The insulators 5.03 tall,
r 2.6 at foot and top and 1.75 at the waist, their picture once round and once up with the dark
groove at v 0.49; on x -43.84, -25.24 and 38.33, y -7.57 on 150.93 and 6.9 on 218.9. The pins
8.06 tall from the arms' tops, their picture once round and once down (lightcblk).
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
WOOD, PORCELAIN, STEEL = "woodb", "insulator", "lightcblk"
PC = Vector((-0.08, 0.01, 0.0))  # the pole's axis
Z0, Z1, R0, R1 = -201.04, 239.93, 8.02, 4.92


def r_pole(z):
    return R0 + (R1 - R0) * (z - Z0) / (Z1 - Z0)


def turned(label, mat, prof, sides, at, uv=None, a0=0.0, axis=None):
    """A piece turned about z from (r, z) points, set at `at`; axis turns z onto that direction."""
    bm = bmesh.new()
    kit.revolve(bm, prof, sides, uv=uv, a0=a0)
    if axis is not None:
        rot = Vector((0, 0, 1)).rotation_difference(axis).to_matrix()
        bmesh.ops.rotate(bm, verts=bm.verts, cent=(0, 0, 0), matrix=rot)
    bmesh.ops.translate(bm, verts=bm.verts, vec=at)
    if uv is None:
        metal_uvs(bm)
    return kit.mesh(bm, label, mat)


def metal_uvs(bm, k=0.08):
    """Steel parts take their dark, speckled picture laid flat along each face's main axis."""
    layer = bm.loops.layers.uv.verify()
    for f in bm.faces:
        n = f.normal
        ax = max(range(3), key=lambda i: abs(n[i]))
        a, b = [i for i in range(3) if i != ax]
        for loop in f.loops:
            co = loop.vert.co
            loop[layer].uv = (0.5 + k * co[a], 0.5 + k * co[b] * 0.25)


def block(bm, centre, axes, half):
    """A box about centre along three unit axes, half its sizes."""
    vs = {}
    for s in ((-1, -1, -1), (1, -1, -1), (1, 1, -1), (-1, 1, -1), (-1, -1, 1), (1, -1, 1), (1, 1, 1), (-1, 1, 1)):
        vs[s] = bm.verts.new(centre + sum((axes[i] * half[i] * s[i] for i in range(3)), Vector()))
    new = []
    for q in (((-1, -1, -1), (-1, 1, -1), (1, 1, -1), (1, -1, -1)), ((-1, -1, 1), (1, -1, 1), (1, 1, 1), (-1, 1, 1)),
              ((-1, -1, -1), (1, -1, -1), (1, -1, 1), (-1, -1, 1)), ((1, 1, -1), (-1, 1, -1), (-1, 1, 1), (1, 1, 1)),
              ((-1, 1, -1), (-1, -1, -1), (-1, -1, 1), (-1, 1, 1)), ((1, -1, -1), (1, 1, -1), (1, 1, 1), (1, -1, 1))):
        new.append(bm.faces.new([vs[s] for s in q]))
    bmesh.ops.recalc_face_normals(bm, faces=new)


# the pole: round and tapered, its top cut with an eased edge and weathered to a low dome
top = [(R1, Z1 - 0.7), (R1 - 0.3, Z1 - 0.1), (R1 - 0.9, Z1 + 0.12), (2.4, Z1 + 0.3), (0.0, Z1 + 0.38)]
prof = [(R0, Z0)] + top


def uv_pole(a, row):
    r, z = prof[row]
    if row <= 2:
        return (a / 360, 0.002 + 3.996 * (z - Z0) / (Z1 - Z0))
    dx, dy = r * math.cos(math.radians(a)), r * math.sin(math.radians(a))
    return (0.1 + 0.0203 * dy, 0.1 - 0.0203 * dx)


parts = [turned("pole", WOOD, prof, 16, PC, uv=uv_pole)]

# the crossarms: their long edges chamfered, the picture as the original's faces carry it
CH = 0.45
ARMS = [((-48.33, 48.79), (-9.54, -5.37), (134.87, 142.92), -1),
        ((-47.78, 49.35), (4.72, 8.89), (202.83, 210.88), 1)]
for (x0, x1), (y0, y1), (z0, z1), side in ARMS:
    sec = [(y0 + CH, z0), (y1 - CH, z0), (y1, z0 + CH), (y1, z1 - CH),
           (y1 - CH, z1), (y0 + CH, z1), (y0, z1 - CH), (y0, z0 + CH)]
    bm = bmesh.new()
    a = [bm.verts.new((x0, y, z)) for y, z in sec]
    b = [bm.verts.new((x1, y, z)) for y, z in sec]
    for i in range(8):
        j = (i + 1) % 8
        bm.faces.new((a[i], a[j], b[j], b[i]))
    bm.faces.new(list(reversed(a)))
    bm.faces.new(b)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.loops.layers.uv.verify()
    arm = kit.mesh(bm, "arm", WOOD)
    kit.plane_uvs(arm)
    parts.append(arm)

    zm = (z0 + z1) / 2
    face = y0 if side < 0 else y1  # the arm's outer face, away from the pole
    out = Vector((0, side, 0))
    yaxis = Vector((0, -side, 0))  # into the pole from the arm's face
    x_c = PC.x
    # the through-bolt: square washer and hex head on the arm, washer, nut and end beyond the pole
    bm = bmesh.new()
    block(bm, Vector((x_c, face + side * 0.1, zm)), [Vector((1, 0, 0)), Vector((0, 1, 0)), Vector((0, 0, 1))], (1.25, 0.1, 1.25))
    far = PC.y - side * (r_pole(zm) - 0.1)
    block(bm, Vector((x_c, far - side * 0.1, zm)), [Vector((1, 0, 0)), Vector((0, 1, 0)), Vector((0, 0, 1))], (1.25, 0.12, 1.25))
    metal_uvs(bm)
    parts.append(kit.mesh(bm, "washers", STEEL))
    parts.append(turned("bolt", STEEL, [(0.0, 0.0), (1.05, 0.0), (1.05, 0.55), (0.85, 0.72), (0.0, 0.75)], 6,
                        Vector((x_c, face + side * 0.2, zm)), axis=out, a0=30))
    parts.append(turned("nut", STEEL, [(0.0, 0.0), (1.05, 0.0), (1.05, 0.7), (0.85, 0.85), (0.0, 0.85)], 6,
                        Vector((x_c, far - side * 0.22, zm)), axis=-out, a0=30))
    parts.append(turned("bolt end", STEEL, [(0.0, 0.0), (0.5, 0.0), (0.5, 1.6), (0.35, 1.75), (0.0, 1.75)], 8,
                        Vector((x_c, far - side * 0.22, zm)), axis=-out))

    # the braces: flat steel from the arm's face down to one lag bolt in the pole's face
    zb = z0 - 21.0
    pole_face = PC.y + side * r_pole(zb)
    bm = bmesh.new()
    for k, dx in enumerate((-20.0, 20.0)):
        p0 = Vector((x_c, pole_face + side * (0.14 + 0.28 * k), zb))
        p1 = Vector((x_c + dx, face + side * 0.12, z0 + 1.6))
        d = (p1 - p0).normalized()
        w = d.cross(Vector((0, 1, 0))).normalized()
        t = w.cross(d)
        p0 -= d * 1.2
        p1 += d * 1.2
        block(bm, (p0 + p1) / 2, [d, w, t], ((p1 - p0).length / 2, 0.8, 0.13))
        # the carriage bolt's dome on the brace's top end
        tip = p1 - d * 1.2 + out * 0.13
        parts.append(turned("brace bolt", STEEL, [(0.0, 0.0), (0.6, 0.0), (0.5, 0.2), (0.3, 0.32), (0.0, 0.36)], 8,
                            tip, axis=out))
    metal_uvs(bm)
    parts.append(kit.mesh(bm, "braces", STEEL))
    parts.append(turned("lag bolt", STEEL, [(0.0, 0.0), (1.0, 0.0), (1.0, 0.5), (0.8, 0.62), (0.0, 0.64)], 6,
                        Vector((x_c, pole_face + side * 0.55, zb)), axis=out, a0=30))

    # the insulators on their pins
    for x in (-43.84, -25.24, 38.33):
        y = (y0 + y1) / 2
        base = Vector((x, y, z1))
        pin = [(1.5, 0.0), (1.5, 0.16), (0.72, 0.18), (0.72, 6.7), (1.25, 7.2), (1.25, 7.45), (0.8, 7.6),
               (0.8, 9.6), (0.5, 9.75), (0.0, 9.76)]
        parts.append(turned("pin", STEEL, pin, 8, base, uv=lambda a, row, p=pin: (a / 360, 1 - p[row][1] / 9.76)))
        under = Vector((x, y, z0))
        parts.append(turned("pin nut", STEEL, [(0.0, -0.95), (1.2, -0.95), (1.2, -0.15), (1.5, -0.15), (1.5, 0.0), (0.0, 0.0)],
                            6, under, a0=30))
        parts.append(turned("pin end", STEEL, [(0.0, -1.65), (0.55, -1.65), (0.72, -1.5), (0.72, -0.95)], 8, under))
        ins = [(0.0, 1.75), (1.1, 1.75), (1.7, 0.9), (2.35, 0.05), (2.62, 0.0), (2.82, 0.25), (2.55, 0.85),
               (2.05, 1.6), (1.85, 2.1), (1.58, 2.32), (1.55, 2.5), (1.6, 2.68), (1.9, 2.9), (2.3, 3.35),
               (2.5, 4.0), (2.45, 4.45), (2.2, 4.82), (1.6, 5.0), (0.0, 5.03)]
        parts.append(turned("insulator", PORCELAIN, ins, 12, Vector((x, y, z1 + 8.01)),
                            uv=lambda a, row, p=ins: (a / 360, min(0.995, max(0.005, p[row][1] / 5.03)))))

kit.finish(parts, sharp=40)
