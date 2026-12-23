"""Build the parking structure's stone pilaster (models/scenery/structural/santamonica/parkingpillar)
anew: the pier's corners eased, its courses parted by real cut joints on the lines the picture
paints them, the carved frieze standing out as a rounded course, the base's torus round, its
plinth block carrying a real sunk panel; the twin pilasters above with their courses jointed,
their lower blocks' panels sunk with the bell-flower chains standing in them, a bead at each
neck and the bowl capitals carrying the two eggs the picture paints on each (the original is a
stack of plain boxes and flat slopes, all of that only painted).

    Blender --background --python tools/blender/prop_parkingpillar.py -- tools/props/parkingpillar.json

Recipe: {"model": "models/scenery/structural/santamonica/parkingpillar.mdl", "method": "build"}

Measured from the original: the pier stands out from the wall (x 0) to x 14.68 at the plinth,
12.37 to 10.8 up its tapered shaft (z -81.84 to 6.53); the pilasters from 12.15 to 115.86, y
-12.86 to -2.87 and mirrored. The picture runs up at one scale everywhere, z = 231.9 v - 116.0,
and across the faces about u = 0.4985 + 0.02614 y. Read off it: the pier's course joints, the
frieze between z -13.76 and -5.59, the plinth's panel (y +-14.88, z -101.16 to -93.92), the
pilasters' joints every 5.4 or so, the flower chains (y +-2.4 about each panel's middle, z 16.3
to 34.7) and the eggs (y +-1.9 about each pilaster's middle, z 110.5 to 115).
"""
import math
import os
import sys

import bmesh
from mathutils import Vector, geometry

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "parkingpillar"
FRONT = lambda c, n: (c, Vector((1, 0, 0)))  # carving maps as the face it is cut into


def off(row, d):
    z, x, ym, yp = row
    return (z, x + d, ym - d, yp + d)


def lerp_row(a, b, z):
    t = (z - a[0]) / (b[0] - a[0])
    return (z,) + tuple(p + t * (q - p) for p, q in zip(a[1:], b[1:]))


def joints(rows, a, b, zs, depth, half):
    """Rows from a to b (straight between) with a V joint cut at each z, plus any extra rows."""
    out = [a]
    for z in zs:
        r = lerp_row(a, b, z)
        out += [lerp_row(a, b, z - half), off(r, -depth), lerp_row(a, b, z + half)]
    rows += out + [b]


def sweep(bm, rows, ch, skip=()):
    """The front and sides between rows of (z, x, y-, y+), front corners eased by ch; the faces of
    (row index, segment) in skip are left for a panel. Returns the rows' points."""
    pts = []
    for z, x, ym, yp in rows:
        sec = [(0.0, ym), (x - ch, ym), (x, ym + ch), (x, yp - ch), (x - ch, yp), (0.0, yp)]
        pts.append([bm.verts.new((px, py, z)) for px, py in sec])
    for i in range(len(rows) - 1):
        a, b = pts[i], pts[i + 1]
        for k in range(5):
            if (i, k) in skip or (a[k].co - b[k].co).length + (a[k + 1].co - b[k + 1].co).length < 1e-6:
                continue
            bm.faces.new((a[k], a[k + 1], b[k + 1], b[k]))
    return pts


def facing(bm, f, n):
    if f.normal.dot(n) < 0:
        f.normal_flip()


def panel(bm, corners, holes, depth, bevel=0.0):
    """A flat face through four corners (bottom left, bottom right, top right, top left, as y and
    z with x on the face's plane) with holes sunk depth into it, their walls stepped in by bevel."""
    c = [v.co.copy() for v in corners]
    n = (c[1] - c[0]).cross(c[3] - c[0]).normalized()

    def on(y, z, d=0.0):
        # the point of the face's plane at (y, z), moved d along its normal
        p = Vector((0.0, y, z))
        p.x = c[0].x - (n.y * (y - c[0].y) + n.z * (z - c[0].z)) / n.x
        return p + n * d

    loops = [c] + [[on(y, z) for y, z in h] for h in holes]
    flat = [p for loop in loops for p in loop]
    verts = list(corners) + [bm.verts.new(p) for p in flat[4:]]
    for tri in geometry.tessellate_polygon(loops):
        f = bm.faces.new([verts[i] for i in tri])
        facing(bm, f, n)
    start = 4
    for h in holes:
        front = verts[start:start + len(h)]
        start += len(h)
        mid = sum((v.co for v in front), Vector()) / len(front)
        back = []
        for v in front:
            p = v.co - n * depth
            if bevel:
                p += (mid - n * depth - p).normalized() * bevel
            back.append(bm.verts.new(p))
        for i in range(len(h)):
            j = (i + 1) % len(h)
            f = bm.faces.new((front[i], front[j], back[j], back[i]))
            facing(bm, f, mid - f.calc_center_median())
        f = bm.faces.new(back)
        facing(bm, f, n)
    return on


def slot(yc, z0, z1, w, seg=6):
    """A rounded slot, its ends half rounds, round from the bottom."""
    pts = []
    for k in range(seg + 1):
        a = math.pi + math.pi * k / seg
        pts.append((yc + w * math.cos(a), z0 + w + w * math.sin(a)))
    for k in range(seg + 1):
        a = math.pi * k / seg
        pts.append((yc + w * math.cos(a), z1 - w + w * math.sin(a)))
    return pts


def dome(bm, centre, axis, ry, rz, h, sides=8, prof=((1.0, 0.0), (0.93, 0.35), (0.7, 0.68), (0.38, 0.9), (0.0, 1.0))):
    """A boss standing out along axis from centre, ry by rz across and h high."""
    up = axis.normalized()
    ey = Vector((0, 1, 0))
    ez = up.cross(ey).normalized()
    ey = ez.cross(up).normalized()
    rings = []
    for r, t in prof:
        if r == 0:
            rings.append([bm.verts.new(centre + up * h * t)])
            continue
        rings.append([bm.verts.new(centre + up * h * t + ey * ry * r * math.cos(2 * math.pi * k / sides)
                                   + ez * rz * r * math.sin(2 * math.pi * k / sides)) for k in range(sides)])
    for a, b in zip(rings, rings[1:]):
        for k in range(sides):
            j = (k + 1) % sides
            f = bm.faces.new((a[k], a[j], b[0]) if len(b) == 1 else (a[k], a[j], b[j], b[k]))
            facing(bm, f, f.calc_center_median() - centre)


# the pier: plinth, its chamfer, the panelled block, a round torus, a cove up to the shaft, the
# shaft with its joints and frieze, and the cornice under the pilasters
rows = [(-115.86, 14.68, -18.61, 18.61), (-105.07, 14.68, -18.61, 18.61),
        (-103.03, 12.53, -16.75, 16.55), (-91.52, 12.53, -16.75, 16.55)]
ib = (-89.04, 9.34, -13.96, 13.76)
rows.append(ib)
for k in range(1, 8):
    t = math.pi * k / 8
    rows.append(off((ib[0] + 4.96 * (1 - math.cos(t)) / 2,) + ib[1:], 1.0 * math.sin(t)))
rows.append((-84.08,) + ib[1:])
s0, s1 = (-81.84, 12.37, -16.61, 16.41), (6.53, 10.8, -15.24, 15.24)
for k in (1, 2, 3):  # the cove, flat at its foot and steep at the shaft
    t = math.pi * k / 8
    rows.append((-84.08 + 2.24 * math.sin(t),) + tuple(p + (q - p) * (1 - math.cos(t)) for p, q in zip(ib[1:], s0[1:])))
shaft = []
joints(shaft, s0, lerp_row(s0, s1, -13.76), [-79.43, -72.86, -66.07, -59.04, -52.25, -45.46, -39.11, -32.54, -25.98, -19.41],
       0.28, 0.3)
rows += shaft
for z, d in ((-13.76, 0.3), (-13.2, 0.62), (-12.0, 0.88), (-10.4, 1.0), (-8.6, 0.95), (-7.0, 0.75), (-6.0, 0.5), (-5.59, 0.42),
             (-5.59, 0.0)):
    rows.append(off(lerp_row(s0, s1, z), d))
rows += [lerp_row(s0, s1, 5.33), off(lerp_row(s0, s1, 5.73), -0.28), lerp_row(s0, s1, 6.13), s1]
nb = (7.13, 9.98, -14.52, 14.52)
for k in (1, 2):
    t = k / 3
    rows.append((6.53 + 0.6 * math.sin(math.pi * t / 2),) + tuple(p + (q - p) * (1 - math.cos(math.pi * t / 2))
                                                                 for p, q in zip(s1[1:], nb[1:])))
rows += [nb, (9.56,) + nb[1:]]
for z, d in ((9.75, 0.5), (10.1, 0.87), (10.45, 0.95), (10.66, 0.82)):
    rows.append(off((z,) + nb[1:], d))
rows.append((12.18, 8.76, -13.45, 13.45))

bm = bmesh.new()
block_row = 2  # the plinth block's face, z -103.03 to -91.52, takes the sunk panel
pts = sweep(bm, rows, 0.3, skip={(block_row, 2)})
bm.faces.new(pts[-1])  # the cornice's top, the pilasters stand on it
a, b = pts[block_row], pts[block_row + 1]
panel(bm, [a[2], a[3], b[3], b[2]], [[(-14.88, -101.16), (14.88, -101.16), (14.88, -93.92), (-14.88, -93.92)]], 0.4, 0.25)
pier = kit.mesh(bm, "pier", MAT)
kit.plane_uvs(pier)
parts = [pier]

# the pilasters: base, panelled block, band, jointed shaft, neck bead, bowl capital and abacus
left = [(12.15, 8.13, -12.86, -2.87), (13.43, 8.13, -12.86, -2.87), (13.6, 8.38, -13.11, -2.62),
        (13.8, 8.82, -13.48, -2.25), (13.94, 9.03, -13.62, -2.07)]
PANEL = len(left) - 1
left += [(36.8, 8.92, -13.36, -2.0), (36.89, 8.08, -12.49, -2.93), (40.23, 8.08, -12.49, -2.93),
         (40.33, 8.62, -13.07, -2.31)]
p0, p1 = (40.49, 8.87, -13.31, -2.05), (107.53, 7.23, -11.25, -3.37)
joints(left, p0, p1, [46.73, 52.62, 58.05, 63.71, 69.6, 75.25, 80.68, 86.12, 91.78, 97.21, 102.43], 0.22, 0.25)
neck = (107.76, 7.5, -11.53, -3.09)
left += [neck, off((107.95,) + neck[1:], 0.35), off((108.25,) + neck[1:], 0.35), (108.45,) + neck[1:], (109.85,) + neck[1:]]
for z, d in ((110.6, 0.7), (111.42, 1.31), (112.25, 1.78), (113.14, 2.12), (113.95, 2.3), (114.79, 2.37), (115.86, 2.37)):
    left.append(off((z,) + neck[1:], d))


def bowl_x(z):
    """The capital's front at z, between the rows above."""
    pr = [(109.85, 7.5), (110.6, 8.2), (111.42, 8.81), (112.25, 9.28), (113.14, 9.62), (113.95, 9.8), (114.79, 9.87), (115.86, 9.87)]
    for (za, xa), (zb, xb) in zip(pr, pr[1:]):
        if za <= z <= zb:
            return xa + (xb - xa) * (z - za) / (zb - za)


for side in (1, -1):
    rows_p = [(z, x, ym, yp) if side > 0 else (z, x, -yp, -ym) for z, x, ym, yp in left]
    bm = bmesh.new()
    pts = sweep(bm, rows_p, 0.2, skip={(PANEL, 2)})
    a, b = pts[PANEL], pts[PANEL + 1]
    yc = -7.845 * side  # the panel's middle
    slots = [slot(yc + dy, 16.3, 34.7, 1.0) for dy in (-2.4, 2.4)]
    on = panel(bm, [a[2], a[3], b[3], b[2]], slots, 0.35)
    body = kit.mesh(bm, "pilaster", MAT)
    kit.plane_uvs(body)
    parts.append(body)

    # the bell-flower chains standing on the slots' floors, and the eggs on the capital
    bm = bmesh.new()
    for dy in (-2.4, 2.4):
        for k in range(6):
            z = 17.3 + k * 3.28
            dome(bm, on(yc + dy, z, -0.36), Vector((1, 0, 0)), 0.8, 0.8, 0.66)
    pc = (rows_p[-1][2] + rows_p[-1][3]) / 2
    za, zb = 110.65, 114.85
    chord = Vector((bowl_x(zb) - bowl_x(za), 0, zb - za))
    axis = Vector((chord.z, 0, -chord.x)).normalized()
    for dy in (-1.9, 1.9):
        base = Vector(((bowl_x(za) + bowl_x(zb)) / 2 - 0.05, pc + dy, (za + zb) / 2))
        dome(bm, base, axis, 1.45, 2.1, 1.1, sides=10)
    carving = kit.mesh(bm, "carving", MAT)
    kit.plane_uvs(carving, pick=FRONT)
    parts.append(carving)

kit.finish(parts, sharp=40)
