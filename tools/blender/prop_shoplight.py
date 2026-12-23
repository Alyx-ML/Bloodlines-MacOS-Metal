"""Build the fluorescent shop light (models/scenery/structural/shoplight: shoplight,
shoplightwithbulbs and the loose tube shoplightbulb) anew: the channel's edges bent round as
sheet metal is, its end plates set in behind a seam, two round knockouts on its back; each
lampholder shaped round its two sockets with its edges eased and a collar standing round each
socket; the tubes round, their glass ending in metal caps the length the picture paints them
(the original is a box with cut corners, two blocks and ten-sided tubes).

    Blender --background --python tools/blender/prop_shoplight.py -- tools/props/shoplightwithbulbs.json

Recipes: {"model": "models/scenery/structural/shoplight/<name>.mdl", "method": "build"}

Measured from the original: the channel x -3.79 to 2.48, y -31.67 to 31.66, z 0.91 to 3.92;
the lampholders x -3.3 to 2.02 down from 0.9 to -2.33, y 29.95 to 31.15 at each end; the tubes
r 1.0 about (-1.92, -0.81) and (0.67, -0.81) from y -29.93 to 29.97, their picture u along them
(0 to 1) and v 0.01 to 0.499 once round from +x toward +z; its metal ends 0.027 of u at each end.
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "shoplight"
X0, X1, Z0, Z1, YE = -3.79, 2.48, 0.91, 3.92, 31.665  # the channel
TUBES = [-1.92, 0.67]  # the tubes' x, about z TZ
TZ, TR = -0.81, 1.0
HX0, HX1, HTOP, HY0, HY1 = -3.3, 2.02, 0.9, 29.95, 31.15  # the lampholders
LOBE = 1.52


def rounded_rect(x0, x1, z0, z1, r, seg=3):
    """A rectangle in (x, z) with its corners rounded, anticlockwise seen from +y."""
    pts = []
    for cx, cz, a0 in ((x1 - r, z0 + r, -90), (x1 - r, z1 - r, 0), (x0 + r, z1 - r, 90), (x0 + r, z0 + r, 180)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((cx + r * math.cos(a), cz + r * math.sin(a)))
    return pts


def loft(bm, sections, close_ends=True):
    """Faces between outlines in (x, z) at successive y, each (y, points); the ends closed."""
    rings = [[bm.verts.new((x, y, z)) for x, z in pts] for y, pts in sections]
    for a, b in zip(rings, rings[1:]):
        n = len(a)
        for k in range(n):
            m = (k + 1) % n
            bm.faces.new((a[k], a[m], b[m], b[k]))
    if close_ends:
        bm.faces.new(list(reversed(rings[0])))
        bm.faces.new(rings[-1])
    return rings


def own_planes(keep):
    """The original's faces of one part only, every one of them usable however few texels it is
    drawn with (the channel's long back is drawn thin and would otherwise be passed over)."""
    planes = kit.Planes(MAT, only=lambda pts, uvs: all(keep(p) for p in pts))
    planes.tris = [(pts, uvs, n, True) for pts, uvs, n, _ in planes.tris]
    return planes


def outward(bm):
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)


def ring_faces(bm, rings, centre, out):
    """Faces between rings of equal size, each turned away from the axis and toward out."""
    for a, b in zip(rings, rings[1:]):
        n = len(a)
        for k in range(n):
            m = (k + 1) % n
            f = bm.faces.new((a[k], a[m], b[m], b[k]))
            c = f.calc_center_median() - centre
            if f.normal.dot(c - out * c.dot(out) + out) < 0:
                f.normal_flip()


def channel():
    """The channel: its bends round, a seam set in near each end, the end plates' edges eased."""
    bm = bmesh.new()
    full = lambda d=0.0, r=0.38: rounded_rect(X0 + d, X1 - d, Z0 + d, Z1 - d, r - d)
    secs = []
    for s in (-1, 1):
        ys = [(YE, 0.12), (YE - 0.12, 0.0), (YE - 0.42, 0.0), (YE - 0.48, 0.07), (YE - 0.54, 0.0)]
        if s < 0:
            secs += [(-y, full(d)) for y, d in ys]
        else:
            secs += [(y, full(d)) for y, d in reversed(ys)]
    loft(bm, secs)
    outward(bm)
    # two round knockouts pressed up out of the channel's back
    for yk in (-13.0, 13.0):
        c = Vector(((X0 + X1) / 2, yk, Z1))
        rings = []
        for r, h in ((0.95, -0.01), (0.95, 0.05), (0.85, 0.09)):
            rings.append([bm.verts.new(c + Vector((r * math.cos(2 * math.pi * k / 14), r * math.sin(2 * math.pi * k / 14), h)))
                          for k in range(14)])
        ring_faces(bm, rings, c, Vector((0, 0, 1)))
        f = bm.faces.new(rings[-1])
        if f.normal.z < 0:
            f.normal_flip()
    bm.loops.layers.uv.verify()
    ob = kit.mesh(bm, "channel", MAT)
    kit.plane_uvs(ob, planes=own_planes(lambda p: p.z > Z0 - 0.05))
    return ob


def holder_outline(d=0.0, seg=9):
    """The lampholder's face: flat across the top and down its sides, round under each socket;
    d sets it in all round. Anticlockwise seen from +y."""
    r = LOBE - d
    xa, xb = TUBES
    xl, xr, top = HX0 + d, HX1 - d, HTOP - d
    mid = (xa + xb) / 2
    # where each round meets its side and where the two meet each other
    a_side_b = -math.degrees(math.acos((xr - xb) / r))  # on the right side, below the middle
    a_mid_b = -180 + math.degrees(math.acos((xb - mid) / r))
    a_mid_a = -math.degrees(math.acos((mid - xa) / r))
    a_side_a = -180 + math.degrees(math.acos((xa - xl) / r))
    pts = [(xl, top)]
    for cx, a0, a1 in ((xa, a_side_a, a_mid_a), (xb, a_mid_b, a_side_b)):
        for k in range(seg + 1):
            a = math.radians(a0 + (a1 - a0) * k / seg)
            pts.append((cx + r * math.cos(a), TZ + r * math.sin(a)))
    pts.append((xr, top))
    return pts  # left top, down and round both sockets, right top: clockwise seen from +y


def holders():
    bm = bmesh.new()
    for s in (-1, 1):
        ys = [HY0, HY0 + 0.1, HY1 - 0.1, HY1]
        ds = [0.1, 0.0, 0.0, 0.1]
        secs = [(s * y, list(reversed(holder_outline(d)))) for y, d in zip(ys, ds)]
        if s < 0:
            secs.reverse()
        loft(bm, secs)
    outward(bm)
    for s in (-1, 1):
        # the collar round each socket, facing the tube
        for x in TUBES:
            c = Vector((x, s * HY0, TZ))
            rings = []
            for r, h in ((1.22, 0.02), (1.22, 0.16), (1.1, 0.22), (1.06, 0.22)):
                rings.append([bm.verts.new(c + Vector((r * math.cos(2 * math.pi * k / 16), -s * h, r * math.sin(2 * math.pi * k / 16))))
                              for k in range(16)])
            ring_faces(bm, rings, c, Vector((0, -s, 0)))
    bm.loops.layers.uv.verify()
    ob = kit.mesh(bm, "holders", MAT)
    kit.plane_uvs(ob, planes=own_planes(lambda p: p.z < HTOP + 0.05 and abs(p.y) > HY0 - 0.1))
    return ob


def tube(x):
    """A tube about y at x: glass, then a metal cap the length the picture paints at each end."""
    y0, y1 = -29.93, 29.97
    cap = 0.027 * (y1 - y0)
    prof = [(0.0, y0 + 0.02), (0.82, y0), (1.05, y0 + 0.12), (1.05, y0 + cap - 0.15), (0.99, y0 + cap - 0.05),
            (TR, y0 + cap + 0.15), (TR, y1 - cap - 0.15), (0.99, y1 - cap + 0.05), (1.05, y1 - cap + 0.15),
            (1.05, y1 - 0.12), (0.82, y1), (0.0, y1 - 0.02)]
    bm = bmesh.new()
    kit.revolve(bm, prof, 16, uv=lambda a, row: ((prof[row][1] - y0) / (y1 - y0), 0.01 + 0.489 * a / 360))
    # turned about z, then laid along y: angle 0 at +x, turning toward +z
    bmesh.ops.rotate(bm, verts=bm.verts, cent=(0, 0, 0), matrix=Matrix.Rotation(math.radians(-90), 3, "X"))
    bmesh.ops.scale(bm, verts=bm.verts, vec=(1, 1, -1))
    bmesh.ops.reverse_faces(bm, faces=bm.faces)
    bmesh.ops.translate(bm, verts=bm.verts, vec=(x, 0, TZ))
    return kit.mesh(bm, "tube", MAT)


if ctx.name == "shoplightbulb":
    parts = [tube(TUBES[1])]
else:
    parts = [channel(), holders()]
    if ctx.name == "shoplightwithbulbs":
        parts += [tube(x) for x in TUBES]
kit.finish(parts, sharp=40)
