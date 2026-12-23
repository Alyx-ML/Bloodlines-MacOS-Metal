"""Build the pair of street payphones (models/scenery/street/payphone/payphone_pair) anew: the hood
with a real back plate, the glass set in steel frames, the sign band's three signs sunk as light
boxes in a frame under a cap plate with a lip, the shelf with a rounded front and the lamp a half
round housing; the phone a loft with rounded corners and its keypad, display bezel, card slot,
knobs, coin return and vault door raised where the picture paints them; the handset with round cups
on a bowed handle, its armoured cord hanging in a loop; the post with rounded corners, a capped
top, straps to the hood and a flange on a base plate with chamfered edges and four anchor bolts.
The cable from the lamp is the original's (the original's hood is a box of flat planes, the phone
a stepped box with everything on it painted).

    Blender --background --python tools/blender/prop_payphone.py -- tools/props/payphone_pair.json

Recipe: {"model": "models/scenery/street/payphone/payphone_pair.mdl", "method": "build"}

Measured from the original (the two phones the same, the second 40.645 on in y): the hood x -5.49
to 12.97, y -30.02 to -7.68, the shelf z 42.36 to 43.66, the glass's front edge from x 7.52 up to
12.97, the sign band z 83.17 to 87.86, the back plate's face at x -4.58; the phone a box x -4.73 to
0.11, y -23.39 to -14.14, z 50.58 to 56.10, stepping in to x -4.31 to -0.70, y -22.76 to -14.78,
up to 73.47, its top sloped to 74.21; its front's picture laid flat (upper u 0.026 + 0.02644 (y +
22.76), v 0.205 + 0.0265 (z - 58.11); lower u 0.009 + 0.02649 (y + 23.39), v 0.006 + 0.0264 (z -
50.58)), the keys, display, slot, knobs, coin return and door found in it; the handset's cups at z
71.95 and 66.1 on the phone's side, y -24.42 to -22.79; the post y -20.96 to -16.73, x -6.70 to
-5.52 above z 46.75 and out to -2.99 at its foot, 2.16; the base x -9.59 to -0.08, y -24.38 to
-13.31, z -0.07 to 2.16. Every part takes the mapping of the original's part where it lies.
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT, GLASS = "payphone01", "payphone01glass"
DY = 40.645  # the second phone, along y


def box_in(lo, hi):
    """An only= test: the original's triangles of phone one lying within a box."""
    lo, hi = Vector(lo), Vector(hi)
    return lambda pts, uvs: all(all(lo[k] - 0.02 <= p[k] <= hi[k] + 0.02 for k in range(3)) for p in pts)


def rrect(x0, x1, y0, y1, r, z, seg=2):
    """A rounded rectangle round z, anticlockwise from above."""
    pts = []
    for cx, cy, a0 in ((x1 - r, y0 + r, -90), (x1 - r, y1 - r, 0), (x0 + r, y1 - r, 90), (x0 + r, y0 + r, 180)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append(Vector((cx + r * math.cos(a), cy + r * math.sin(a), z)))
    return pts


def loft(bm, rings, caps=(True, True)):
    vs = [[bm.verts.new(p) for p in ring] for ring in rings]
    n = len(rings[0])
    for r0, r1 in zip(vs, vs[1:]):
        for i in range(n):
            bm.faces.new((r0[i], r0[(i + 1) % n], r1[(i + 1) % n], r1[i]))
    if caps[0]:
        bm.faces.new(list(reversed(vs[0])))
    if caps[1]:
        bm.faces.new(vs[-1])
    return vs


def extrude(bm, loop, axis, a, b):
    """A closed loop of points across axis (a Vector, unit), carried from a to b along it, capped."""
    return loft(bm, [[p + axis * a for p in loop], [p + axis * b for p in loop]])


def block(bm, lo, hi):
    lo, hi = Vector(lo), Vector(hi)
    bmesh.ops.create_cube(bm, size=1.0, matrix=Matrix.LocRotScale((lo + hi) / 2, None, hi - lo))


def raised(bm, p0, p1, height, inset, x0, sign=1):
    """A raised pad on a face at x0 facing +x: base rectangle (y, z) p0 to p1, its top inset."""
    (ya, za), (yb, zb) = p0, p1
    base = [Vector((x0 - 0.02 * sign, y, z)) for y, z in ((ya, za), (yb, za), (yb, zb), (ya, zb))]
    top = [Vector((x0 + height * sign, y, z)) for y, z in ((ya + inset, za + inset), (yb - inset, za + inset),
                                                            (yb - inset, zb - inset), (ya + inset, zb - inset))]
    loft(bm, [base, top], caps=(False, True))


def bezel(bm, p0, p1, width, height, x0):
    """A raised frame round a window on a face at x0 facing +x."""
    (ya, za), (yb, zb) = p0, p1
    rect = lambda d, x: [Vector((x, y, z)) for y, z in ((ya - d, za - d), (yb + d, za - d), (yb + d, zb + d), (ya - d, zb + d))]
    loft(bm, [rect(width, x0 - 0.02), rect(width, x0 + height), rect(0.0, x0 + height), rect(0.0, x0 - 0.02)],
         caps=(False, False))


def knob(bm, c, r, h, sides=8):
    ring = lambda rad, dx: [c + Vector((dx, rad * math.cos(2 * math.pi * k / sides), rad * math.sin(2 * math.pi * k / sides)))
                            for k in range(sides)]
    loft(bm, [ring(r, -0.02), ring(r, h * 0.7), ring(r * 0.75, h)], caps=(False, True))


def tube(bm, path, ra, rb, sides, up=Vector((0, 0, 1))):
    """A tube along a path, its section an ellipse (ra across, rb along up), ends open."""
    rings = []
    for i, p in enumerate(path):
        t = (path[min(i + 1, len(path) - 1)] - path[max(i - 1, 0)]).normalized()
        side = t.cross(up).normalized()
        u2 = t.cross(side)
        rings.append([p + ra * math.cos(2 * math.pi * k / sides) * side + rb * math.sin(2 * math.pi * k / sides) * u2
                      for k in range(sides)])
    return loft(bm, rings, caps=(False, False))


def finish_part(bm, label, mat=MAT, recalc=True):
    if recalc:
        bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


front = lambda c, n: (c, Vector((1, 0, 0)))
BACK = box_in((-4.6, -30.1, 43.6), (-4.5, -7.6, 83.2))  # the back plate's rusted face


def rust_behind(ob):
    """Faces looking back (the original has none) take the back plate's rusted face, seen through."""
    planes = kit.Planes(MAT, BACK)
    me = ob.data
    uv = me.uv_layers.active.data
    for p in me.polygons:
        if p.normal.x > -0.7:
            continue
        tri = planes.nearest(p.center, Vector((1, 0, 0)))
        # the sign band's back and the shelf's lie past the rusted face's ends: moved onto it
        shift = Vector((0, 0, -4.8 if p.center.z > 83.17 else 1.4 if p.center.z < 43.66 else 0.0))
        for i in p.loop_indices:
            uv[i].uv = kit.Planes.uv_at(tri, me.vertices[me.loops[i].vertex_index].co + shift)  # small fronts' sides carry the front's picture
parts = []

# --- the hood -------------------------------------------------------------------------------------
HX0, HX1, HY0, HY1 = -5.49, 12.97, -30.02, -7.68
SIDE = 0.56  # the side frames' depth
# the back plate between the sides
bm = bmesh.new()
block(bm, (HX0, HY0 + SIDE, 43.66), (-4.58, HY1 - SIDE, 83.17))
ob = finish_part(bm, "back")
kit.plane_uvs(ob, only=BACK)
rust_behind(ob)
parts.append(ob)

# the side frames: a steel ring round each trapezoid of glass, the glass set in its middle
TRAP = [(HX0, 43.66), (7.52, 43.66), (12.97, 83.17), (HX0, 83.17)]  # anticlockwise in (x, z)


def inset_loop(loop, d):
    out = []
    n = len(loop)
    for i in range(n):
        p, a, b = Vector(loop[i]), Vector(loop[i - 1]), Vector(loop[(i + 1) % n])
        e1, e2 = (p - a).normalized(), (b - p).normalized()
        n1, n2 = Vector((-e1.y, e1.x)), Vector((-e2.y, e2.x))
        out.append(p + (n1 + n2) * (d / (1 + n1.dot(n2))))
    return out


for y_out, y_in in ((HY0, HY0 + SIDE), (HY1, HY1 - SIDE)):
    bm = bmesh.new()
    outer, inner = TRAP, inset_loop(TRAP, 0.42)
    xz = lambda p, y: Vector((p[0], y, p[1]))
    o0, o1 = [bm.verts.new(xz(p, y_out)) for p in outer], [bm.verts.new(xz(p, y_in)) for p in outer]
    i0, i1 = [bm.verts.new(xz(p, y_out)) for p in inner], [bm.verts.new(xz(p, y_in)) for p in inner]
    for k in range(4):
        j = (k + 1) % 4
        for a, b in ((o0, i0), (i1, o1), (o1, o0), (i0, i1)):
            bm.faces.new((a[k], a[j], b[j], b[k]))
    ob = finish_part(bm, "frame")
    uv = ob.data.uv_layers.active.data
    for loop in ob.data.loops:  # the steel border of the picture's big panel, along the height
        z = ob.data.vertices[loop.vertex_index].co.z
        uv[loop.index].uv = (0.069 + 0.554 * min(max((83.17 - z) / 39.51, 0.0), 1.0), 0.970)
    parts.append(ob)
    # the glass, a thin sheet inside the frame's inner edge
    bm = bmesh.new()
    mid = (y_out + y_in) / 2
    loft(bm, [[xz(p, mid - 0.05) for p in inset_loop(TRAP, 0.36)], [xz(p, mid + 0.05) for p in inset_loop(TRAP, 0.36)]])
    ob = finish_part(bm, "glass", GLASS)
    kit.plane_uvs(ob, source=GLASS, only=box_in((-5.5, -30.1, 43.6), (13.0, -7.6, 83.2)))
    parts.append(ob)

# the sign band: a box whose three signs are sunk as light boxes in a frame
bm = bmesh.new()
keyed = {}


def kv(p):
    k = tuple(round(c, 4) for c in p)
    if k not in keyed:
        keyed[k] = bm.verts.new(p)
    return keyed[k]


def sign_face(cs, n, w=0.38, depth=0.12):
    cs = [Vector(c) for c in cs]
    ins = [cs[i] + ((cs[(i + 1) % 4] - cs[i]).normalized() + (cs[i - 1] - cs[i]).normalized()) * w for i in range(4)]
    rec = [p - n * depth for p in ins]
    for i in range(4):
        j = (i + 1) % 4
        bm.faces.new((kv(cs[i]), kv(cs[j]), kv(ins[j]), kv(ins[i])))
        bm.faces.new((kv(ins[i]), kv(ins[j]), kv(rec[j]), kv(rec[i])))
    bm.faces.new([kv(p) for p in rec])


Z0, Z1 = 83.17, 87.86
c = lambda x, y, z: (x, y, z)
sign_face([c(HX1, HY0, Z0), c(HX1, HY1, Z0), c(HX1, HY1, Z1), c(HX1, HY0, Z1)], Vector((1, 0, 0)))
sign_face([c(HX0, HY0, Z0), c(HX1, HY0, Z0), c(HX1, HY0, Z1), c(HX0, HY0, Z1)], Vector((0, -1, 0)))
sign_face([c(HX1, HY1, Z0), c(HX0, HY1, Z0), c(HX0, HY1, Z1), c(HX1, HY1, Z1)], Vector((0, 1, 0)))
for quad in ([c(HX0, HY1, Z0), c(HX0, HY0, Z0), c(HX0, HY0, Z1), c(HX0, HY1, Z1)],  # back
             [c(HX0, HY0, Z1), c(HX1, HY0, Z1), c(HX1, HY1, Z1), c(HX0, HY1, Z1)],  # top
             [c(HX0, HY1, Z0), c(HX1, HY1, Z0), c(HX1, HY0, Z0), c(HX0, HY0, Z0)]):  # under
    bm.faces.new([kv(Vector(p)) for p in quad])
ob = finish_part(bm, "signs")
kit.plane_uvs(ob, only=box_in((HX0, HY0, Z0), (HX1, HY1, Z1)))
rust_behind(ob)
parts.append(ob)

# the cap plate over it, standing out a little with its top edge eased
bm = bmesh.new()
loft(bm, [rrect(HX0 - 0.25, HX1 + 0.25, HY0 - 0.25, HY1 + 0.25, 0.2, Z1 - 0.02),
          rrect(HX0 - 0.25, HX1 + 0.25, HY0 - 0.25, HY1 + 0.25, 0.2, Z1 + 0.16),
          rrect(HX0 - 0.15, HX1 + 0.15, HY0 - 0.15, HY1 + 0.15, 0.12, Z1 + 0.26)])
ob = finish_part(bm, "cap")
kit.plane_uvs(ob, pick=lambda c, n: (c, Vector((0, 0, 1))), only=box_in((HX0, HY0, Z1), (HX1, HY1, Z1)))
parts.append(ob)

# the shelf, its front rounded
bm = bmesh.new()
nose = [(7.12 + 0.4 * math.cos(math.radians(a)), 43.01 + 0.65 * math.sin(math.radians(a))) for a in range(-90, 91, 30)]
loop = [Vector((HX0, 0, 42.36))] + [Vector((x, 0, z)) for x, z in nose] + [Vector((HX0, 0, 43.66))]
extrude(bm, loop, Vector((0, 1, 0)), HY0, HY1)
ob = finish_part(bm, "shelf")
kit.plane_uvs(ob, only=box_in((HX0, HY0, 42.36), (7.52, HY1, 43.66)))
rust_behind(ob)
parts.append(ob)

# the lamp on the cap: a half round housing with end plates
bm = bmesh.new()
arc = [Vector((0, -23.1 + 1.29 * math.cos(math.radians(a)), Z1 + 0.2 + 1.29 * math.sin(math.radians(a)) * 0.9))
       for a in range(0, 181, 20)]
extrude(bm, arc, Vector((1, 0, 0)), 1.39, 6.66)
for x in (1.39, 6.66):  # the end plates, a little larger
    plate = [Vector((x, p.y + (p.y + 23.1) * 0.08, Z1 + 0.2 + (p.z - Z1 - 0.2) * 1.08)) for p in arc]
    extrude(bm, plate, Vector((1, 0, 0)), -0.08, 0.08)
ob = finish_part(bm, "lamp")
kit.transfer_uvs(ob)
parts.append(ob)

# --- the phone --------------------------------------------------------------------------------------
bm = bmesh.new()
STEPS = [((-4.73, 0.11, -23.39, -14.14), 50.58, 0.3), ((-4.73, 0.11, -23.39, -14.14), 56.10, 0.3),
         ((-4.68, -0.31, -23.09, -14.45), 56.58, 0.25), ((-4.52, -0.49, -23.09, -14.45), 57.63, 0.25),
         ((-4.31, -0.69, -22.76, -14.78), 58.11, 0.25), ((-4.31, -0.70, -22.76, -14.78), 73.47, 0.25),
         ((-3.92, -1.09, -21.70, -15.84), 74.21, 0.2)]
loft(bm, [rrect(*rect, r, z) for rect, z, r in STEPS])
ob = finish_part(bm, "phone")
kit.plane_uvs(ob, only=box_in((-4.74, -23.4, 50.57), (0.12, -14.13, 74.22)))
parts.append(ob)


def upper(col, row):  # a pixel of the picture on the phone's upper front, as (y, z)
    return (-22.76 + (col / 512 - 0.026) / 0.02644, 58.11 + (1 - row / 512 - 0.205) / 0.0265)


def lower(col, row):
    return (-23.39 + (col / 512 - 0.009) / 0.02649, 50.58 + (1 - row / 512 - 0.006) / 0.0264)


bm = bmesh.new()
FU, FL = -0.70, 0.11  # the fronts
for col in (57, 71, 85):  # the keys
    for row in (253, 262, 270, 279):
        y, z = upper(col, row)
        raised(bm, (y - 0.4, z - 0.24), (y + 0.4, z + 0.24), 0.16, 0.07, FU)
bezel(bm, upper(43, 291), upper(97, 244), 0.0, 0.1, FU)  # round the keypad
bezel(bm, upper(50, 384), upper(87, 356), 0.18, 0.14, FU)  # round the display
raised(bm, upper(48, 228), upper(92, 217), 0.22, 0.06, FU)  # the card slot's housing
knob(bm, Vector((FU, *upper(100, 240))), 0.3, 0.22)
knob(bm, Vector((FU, *upper(68, 302))), 0.24, 0.16)
bezel(bm, lower(18, 493), lower(43, 443), 0.12, 0.14, FL)  # the coin return
raised(bm, lower(63, 495), lower(117, 443), 0.1, 0.04, FL)  # the vault door
knob(bm, Vector((FL + 0.1, *lower(89, 456))), 0.3, 0.2)
ob = finish_part(bm, "keys", recalc=False)
kit.plane_uvs(ob, pick=front, only=box_in((-4.74, -23.4, 50.57), (0.12, -14.13, 74.22)))
parts.append(ob)

# the handset on the phone's side: two round cups facing back, a bowed handle between them
bm = bmesh.new()
HY = -23.6
for zc in (71.95, 66.1):
    ring = lambda r, x: [Vector((x, HY + r * math.cos(2 * math.pi * k / 10), zc + r * math.sin(2 * math.pi * k / 10)))
                         for k in range(10)]
    loft(bm, [ring(0.62, -2.63), ring(0.8, -2.5), ring(0.8, -2.1), ring(0.55, -1.8)])
spine = kit.chaikin([(-1.95, 71.5), (-1.2, 70.4), (-1.2, 67.4), (-1.95, 66.5)], 2)
tube(bm, [Vector((x, HY, z)) for x, z in spine], 0.5, 0.32, 8, up=Vector((1, 0, 0)))
ob = finish_part(bm, "handset", recalc=False)
kit.transfer_uvs(ob)
parts.append(ob)

# its armoured cord hanging in a loop down into the phone's shoulder
bm = bmesh.new()
path = [Vector(p) for p in kit.chaikin([(-2.2, -23.6, 65.3), (-2.25, -24.5, 63.2), (-2.3, -24.9, 60.6),
                                         (-2.25, -24.0, 58.6), (-2.2, -22.95, 57.9)], 2)]
rings = tube(bm, path, 0.24, 0.24, 6, up=Vector((1, 0, 0)))
lens = [0.0]
for p, q in zip(path, path[1:]):
    lens.append(lens[-1] + (q - p).length)
place = {v: (i, k) for i, ring in enumerate(rings) for k, v in enumerate(ring)}
uvl = bm.loops.layers.uv.verify()
for f in bm.faces:  # round the ribbed strip, along it as the original's cord
    ks = [place[v][1] for v in f.verts]
    for loop in f.loops:
        i, k = place[loop.vert]
        if k == 0 and 5 in ks:  # the seam's column closes at the far side
            k = 6
        loop[uvl].uv = (0.896 + 0.1 * k / 6, 0.867 + 0.133 * lens[i] / 1.44)
ob = finish_part(bm, "cord", recalc=False)
parts.append(ob)

# --- the post, its straps and the base ---------------------------------------------------------------
bm = bmesh.new()
loft(bm, [rrect(-6.66, -2.99, -20.96, -16.73, 0.35, 2.16), rrect(-6.70, -5.52, -20.96, -16.73, 0.3, 46.75),
          rrect(-6.70, -5.52, -20.96, -16.73, 0.3, 87.91), rrect(-6.85, -5.37, -21.11, -16.58, 0.3, 87.91),
          rrect(-6.85, -5.37, -21.11, -16.58, 0.3, 88.2), rrect(-6.45, -5.77, -19.6, -18.1, 0.2, 88.6)])
ob = finish_part(bm, "post")
kit.plane_uvs(ob, only=box_in((-6.71, -20.97, 2.1), (-2.98, -16.72, 89.3)))
parts.append(ob)

bm = bmesh.new()
for z in (49.5, 80.5):  # straps round the post's back, out to the hood's back plate
    block(bm, (-6.88, -21.11, z), (-6.70, -16.58, z + 0.9))
    for y0, y1 in ((-21.11, -20.96), (-16.73, -16.58)):
        block(bm, (-6.88, y0, z), (HX0 + 0.02, y1, z + 0.9))
ob = finish_part(bm, "straps", recalc=False)
kit.transfer_uvs(ob)
parts.append(ob)

bm = bmesh.new()
loft(bm, [rrect(-9.59, -0.08, -24.38, -13.31, 0.2, -0.07), rrect(-9.59, -0.08, -24.38, -13.31, 0.2, 1.86),
          rrect(-9.29, -0.38, -24.08, -13.61, 0.1, 2.16)])
loft(bm, [rrect(-6.96, -2.69, -21.26, -16.43, 0.35, 2.1), rrect(-6.96, -2.69, -21.26, -16.43, 0.35, 2.42),
          rrect(-6.86, -2.79, -21.16, -16.53, 0.3, 2.5)])  # the post's flange
ob = finish_part(bm, "base")
kit.plane_uvs(ob, only=box_in((-9.6, -24.39, -0.08), (-0.07, -13.3, 2.17)))
parts.append(ob)

bm = bmesh.new()
for x in (-8.6, -1.07):  # the anchor bolts: a washer, a nut, the stud's end
    for y in (-23.4, -14.3):
        c = Vector((x, y, 2.16))
        hexa = lambda r, h, s=6, a0=0.0: [c + Vector((r * math.cos(a0 + 2 * math.pi * k / s), r * math.sin(a0 + 2 * math.pi * k / s), h))
                                           for k in range(s)]
        loft(bm, [hexa(0.5, -0.02, 8), hexa(0.5, 0.08, 8)], caps=(False, True))
        loft(bm, [hexa(0.36, 0.06), hexa(0.36, 0.36)], caps=(False, True))
        loft(bm, [hexa(0.17, 0.34, 6, 0.5), hexa(0.17, 0.55, 6, 0.5)], caps=(False, True))
ob = finish_part(bm, "bolts", recalc=False)
kit.transfer_uvs(ob)
parts.append(ob)

# the lamp's cable, the original's, kept as it is
src = ctx.sources[MAT].data
bm = bmesh.new()
bm.from_mesh(src)
cable = box_in((-9.02, -23.36, -0.44), (1.44, -11.25, 90.2))
phone_box = box_in((-4.74, -23.4, 50.57), (0.12, -14.13, 74.22))
bmesh.ops.delete(bm, geom=[f for f in bm.faces if not cable([v.co for v in f.verts], None)
                           or phone_box([v.co for v in f.verts], None)
                           or box_in((-9.6, -24.39, -0.08), (-0.07, -13.3, 2.17))([v.co for v in f.verts], None)
                           or box_in((-6.71, -20.97, 2.1), (-2.98, -16.72, 89.3))([v.co for v in f.verts], None)
                           or box_in((1.38, -24.39, 87.9), (6.67, -21.8, 90.71))([v.co for v in f.verts], None)],
                 context="FACES")
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the game's winding, as Blender's
ob = kit.mesh(bm, "cable", MAT)
kit.bpy.context.view_layer.objects.active = ob
kit.bpy.ops.mesh.customdata_custom_splitnormals_clear()
parts.append(ob)

# the second phone, the same, along y
twins = []
for ob in parts:
    t = ob.copy()
    t.data = ob.data.copy()
    t.data.transform(Matrix.Translation((0, DY, 0)))
    kit.bpy.context.collection.objects.link(t)
    twins.append(t)
kit.finish(parts + twins, sharp=40)
