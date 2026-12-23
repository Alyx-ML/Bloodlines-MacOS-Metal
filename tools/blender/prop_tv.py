"""Build the haven's television (models/scenery/furniture/tvmodern/tvmodern) anew: a front bezel
with rounded edges and a sloped lip round the screen, a curved glass screen set in behind
the lip, the curved chin below it with a real power button in its ring and a small light,
a parting line where the bezel meets the back cover, the back cover tapering to the tube's
neck with its connector panel recessed, a plinth under it all on four rubber feet.

    Blender --background --python tools/blender/prop_tv.py -- tools/props/tvmodern.json

Recipe: {"model": "models/scenery/furniture/tvmodern/tvmodern.mdl", "method": "build"}

The set faces -x. Its sizes are the original's, measured from it: the bezel's front at
x -9.34, the screen's opening (y -13.8 to 14.26, z 5.45 to 26.56) sloping in to the glass at
x -8.38, the chin bowing out to x -10.89 between z 1.78 and 5.45, the back cover's sections
taken from slices of the original. In the haven a func_monitor plays the news over the
screen, so no part of the new glass stands in front of the old screen's plane: its middle
is on it and its edges curve back. The button and the light stand where the texture paints
them on the chin (y 6.8 and 5.4, z 3.9). Every face takes the mapping of the original's
face nearest it facing its way (prop_kit.plane_uvs): the original's texture, no new one.
"""
import math
import os
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "tvmodern"
YC = 0.23  # the set's middle across
FRONT, GLASS = -9.34, -8.38
BULGE = 0.5  # how far the glass's corners lie behind its middle


def corner_ring(hb, ht, z0, z1, r, seg, yc=YC):
    """A rounded section in (y, z): half widths at the bottom and top, its corners' radius."""
    pts = []
    for cy, cz, a0 in ((yc - hb + r, z0 + r, 180), (yc + hb - r, z0 + r, 270),
                       (yc + ht - r, z1 - r, 0), (yc - ht + r, z1 - r, 90)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((cy + r * math.cos(a), cz + r * math.sin(a)))
    return pts


def loft(stations, seg=4, label="body"):
    """A closed body through sections (x, half width bottom, top, z bottom, top, radius)."""
    bm = bmesh.new()
    rings = [[bm.verts.new((x, y, z)) for y, z in corner_ring(hb, ht, z0, z1, r, seg)]
             for x, hb, ht, z0, z1, r in stations]
    n = len(rings[0])
    for a, b in zip(rings, rings[1:]):
        for j in range(n):
            bm.faces.new((a[j], a[(j + 1) % n], b[(j + 1) % n], b[j]))
    bm.faces.new(rings[0])
    bm.faces.new(list(reversed(rings[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, MAT)


def block(lo, hi, ease, seg=2, label="block"):
    bm = bmesh.new()
    for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
        v.co = Vector([lo[i] if v.co[i] < 0 else hi[i] for i in range(3)])
    if ease:
        bmesh.ops.bevel(bm, geom=list(bm.edges), offset=ease, segments=seg, profile=0.5,
                        affect="EDGES", clamp_overlap=True)
    return kit.mesh(bm, label, MAT)


def disc(centre, axis, r_back, r_front, depth, segs=20, label="disc"):
    """A short cylinder (or cone) on axis, its front face depth out along it from centre."""
    bm = bmesh.new()
    turn = Vector((0, 0, 1)).rotation_difference(axis).to_matrix().to_4x4()
    bmesh.ops.create_cone(bm, cap_ends=True, segments=segs, radius1=r_back, radius2=r_front, depth=depth,
                          matrix=Matrix.Translation(centre + axis * (depth / 2)) @ turn)
    return kit.mesh(bm, label, MAT)


def cut(ob, cutter):
    mod = ob.modifiers.new("cut", "BOOLEAN")
    mod.operation, mod.object, mod.solver = "DIFFERENCE", cutter, "EXACT"
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=mod.name)
    bpy.data.objects.remove(cutter)


parts = []

# the bezel: a block with rounded edges, the screen's opening cut through its front, sloping
# in from the front to the glass and then straight back into a pocket the glass sits in
bezel = block((FRONT, -15.66, 1.78), (-2.45, 16.12, 28.6), 0.7, 3, "bezel")


def opening(x, grow, r):
    yl, yr, zb, zt = -13.57 - grow * 0.23, 14.03 + grow * 0.23, 5.63 - grow * 0.18, 26.38 + grow * 0.18
    hw = (yr - yl) / 2
    return (x, hw, hw, zb, zt, r)


cutter = loft([opening(-9.8, 1.48, 1.0), opening(FRONT, 1.0, 0.9), opening(GLASS, 0, 0.7),
               opening(-7.2, 0, 0.7)], seg=4, label="cutter")
cut(bezel, cutter)
parts.append(bezel)

# the glass: a slab whose front curves back from its middle on the old screen's plane
GW, GH = (14.03 + 13.57) / 2 - 0.04, (26.38 - 5.63) / 2 - 0.04
GY, GZ, GR = (14.03 - 13.57) / 2, (26.38 + 5.63) / 2, 0.7
NS, NT = 15, 12
bm = bmesh.new()


def glass_point(s, t):
    m = max(abs(s), abs(t))
    if m == 0:
        return Vector((GLASS, GY, GZ))
    qy, qz = s / m * GW, t / m * GH
    if abs(qy) > GW - GR and abs(qz) > GH - GR:  # a corner: onto its arc
        cy, cz = math.copysign(GW - GR, qy), math.copysign(GH - GR, qz)
        d = Vector((qy - cy, qz - cz)).normalized() * GR
        qy, qz = cy + d.x, cz + d.y
    y, z = m * qy, m * qz
    return Vector((GLASS + BULGE * ((y / GW) ** 2 + (z / GH) ** 2) / 2, GY + y, GZ + z))


grid = [[bm.verts.new(glass_point(-1 + 2 * i / (NS - 1), -1 + 2 * j / (NT - 1))) for j in range(NT)]
        for i in range(NS)]
back = [[bm.verts.new((-7.3, v.co.y, v.co.z)) for v in col] for col in grid]
for i in range(NS - 1):
    for j in range(NT - 1):
        bm.faces.new((grid[i][j], grid[i + 1][j], grid[i + 1][j + 1], grid[i][j + 1]))
        bm.faces.new((back[i][j + 1], back[i + 1][j + 1], back[i + 1][j], back[i][j]))
border = ([(i, 0) for i in range(NS - 1)] + [(NS - 1, j) for j in range(NT - 1)]
          + [(i, NT - 1) for i in range(NS - 1, 0, -1)] + [(0, j) for j in range(NT - 1, 0, -1)])
for (i0, j0), (i1, j1) in zip(border, border[1:] + border[:1]):
    bm.faces.new((grid[i0][j0], back[i0][j0], back[i1][j1], grid[i1][j1]))
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
parts.append(kit.mesh(bm, "glass", MAT))

# the chin: bowing out below the screen, its front edges rounded
HALF = 15.19


def chin_x(y):
    return FRONT - 1.55 * (1 - ((y - YC) / HALF) ** 2)


bm = bmesh.new()
ys = [YC - HALF + 2 * HALF * k / 24 for k in range(25)]
outline = [(chin_x(y), y) for y in ys] + [(-9.0, YC + HALF), (-9.0, YC - HALF)]
base = bm.faces.new([bm.verts.new((x, y, 1.78)) for x, y in outline])
top = bmesh.ops.extrude_face_region(bm, geom=[base])
for v in [g for g in top["geom"] if isinstance(g, bmesh.types.BMVert)]:
    v.co.z = 5.45
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
front_edges = [e for e in bm.edges if all(v.co.x < FRONT - 0.05 for v in e.verts)
               and abs(e.verts[0].co.z - e.verts[1].co.z) < 0.01]
bmesh.ops.bevel(bm, geom=front_edges, offset=0.35, segments=2, profile=0.5, affect="EDGES", clamp_overlap=True)
parts.append(kit.mesh(bm, "chin", MAT))

# the power button in its ring, and the light beside it, where the texture paints them
for y, kind in ((6.8, "button"), (5.4, "light")):
    slope = 1.55 * 2 * (y - YC) / HALF ** 2  # the chin's front turns towards +y this much
    n = Vector((-1, slope, 0)).normalized()
    at = Vector((chin_x(y), y, 3.93))
    if kind == "button":
        parts.append(disc(at - n * 0.15, n, 0.8, 0.78, 0.22, 24, "ring"))
        parts.append(disc(at - n * 0.15, n, 0.56, 0.48, 0.45, 24, "button"))
    else:
        bm = bmesh.new()
        bmesh.ops.create_uvsphere(bm, u_segments=8, v_segments=6, radius=0.14, matrix=Matrix.Translation(at))
        parts.append(kit.mesh(bm, "light", MAT))

# the back cover, from the parting line to the tube's end, its sections the original's
parts.append(loft([
    (-2.3, 15.75, 15.75, 1.35, 28.45, 1.0),
    (-1.5, 15.7, 14.98, 1.3, 28.42, 1.1),
    (-1.0, 15.1, 14.45, 1.3, 28.34, 1.2),
    (-0.5, 14.5, 13.7, 1.3, 28.24, 1.2),
    (0.0, 14.05, 12.6, 1.3, 28.1, 1.3),
    (1.0, 13.4, 11.9, 1.3, 26.84, 1.3),
    (2.0, 12.74, 11.4, 1.3, 25.12, 1.3),
    (3.0, 12.1, 10.9, 1.3, 23.4, 1.3),
    (4.0, 11.45, 10.4, 1.3, 22.47, 1.2),
    (5.5, 10.45, 9.7, 1.35, 22.2, 1.1),
    (7.3, 9.25, 9.1, 1.4, 21.92, 1.0),
    (7.5, 9.05, 8.9, 1.6, 21.72, 0.8),
], seg=4, label="cover"))
# the parting line: a core between the bezel and the cover, a little smaller than both
parts.append(block((-2.6, -15.2, 2.0), (-2.15, 15.66, 28.1), 0.0, label="core"))
# the connector panel, recessed into the cover's back below the neck
cover = parts[-2]
cut(cover, block((7.15, YC - 6.0, 2.6), (7.9, YC + 6.0, 9.6), 0.0, label="recess"))

# the tube's neck at the top of the back, its back plate inset
parts.append(loft([
    (7.2, 8.5, 8.4, 11.0, 21.75, 0.7),
    (10.8, 7.9, 7.8, 11.4, 21.55, 0.7),
    (11.1, 7.6, 7.5, 11.7, 21.3, 0.5),
    (11.1, 6.9, 6.8, 12.4, 20.6, 0.4),
    (10.95, 6.9, 6.8, 12.4, 20.6, 0.4),
], seg=3, label="neck"))

# the plinth, its front edge chamfered under the chin, on four rubber feet
bm = bmesh.new()
profile = [(-8.4, 0.36), (-1.2, 0.36), (-1.2, 1.85), (-8.9, 1.85), (-8.9, 1.3)]
f = bm.faces.new([bm.verts.new((x, -14.73, z)) for x, z in profile])
ext = bmesh.ops.extrude_face_region(bm, geom=[f])
for v in [g for g in ext["geom"] if isinstance(g, bmesh.types.BMVert)]:
    v.co.y = 15.19
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
bmesh.ops.bevel(bm, geom=list(bm.edges), offset=0.15, segments=1, affect="EDGES", clamp_overlap=True)
parts.append(kit.mesh(bm, "plinth", MAT))
for x in (-7.2, -2.4):
    for y in (YC - 12.6, YC + 12.6):
        parts.append(disc(Vector((x, y, -0.14)), Vector((0, 0, 1)), 1.0, 0.9, 0.52, 16, "foot"))

planes = kit.Planes(MAT)
for ob in parts:
    kit.plane_uvs(ob, planes=planes)
kit.finish(parts, sharp=40)
