"""Build the ribbed street trash can (models/scenery/street/trashcan1/trashcan1_base) anew as a
real galvanised can: a round tapered wall with its fourteen ribs raised where the texture
paints them, a rolled rim, a rolled foot ring, and the inside and bottom as the original's.

    Blender --background --python tools/blender/prop_trashcan.py -- tools/props/trashcan1_base.json

Recipe: {"model": "models/scenery/street/trashcan1/trashcan1_base.mdl", "method": "build"}

The original's wall is a cone from radius 9.496 at z 0.05 to 11.589 at z 35.177, with u running
round it (2.3357 times the texture's width a turn, u 2.471 at 10 degrees) and v up it. The
texture has six ribs across its width, each a bright bar 13 texels wide centred on texel 23.5
and 42.67 apart, from texel row 14 to 236. The new wall keeps the same UVs, worked out from the
angle and height, so its raised ribs sit exactly under the painted ones. The rim and the
foot ring take the top and bottom rows of the texture; the inside (rust1_clr, shared with
the dumpsters) and the bottom (trashcanlid_clr, shared with the lid) keep the original's
mappings: the inside wall wrapped once round, the lip, floor and bottom projected from above.
"""
import math
import os
import sys

import bmesh

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
SIDE, RUST, BOTTOM = "trashcanside_clr", "rust1_clr", "trashcanlid_clr"
ZB, ZT, RB, RT = 0.05, 35.177, 9.496, 11.589  # the wall's foot and top
U_PER_DEG, U10 = 2.3357 / 360, 2.471
PERIOD, CENTRE, HALF = 1 / 6, 23.5 / 256, 6.5 / 256  # ribs in u: spacing, first centre, half width
RIB_LO, RIB_HI = 1 - 236 / 256, 1 - 14 / 256  # ribs in v
H = 0.35  # how far the ribs stand out


def r_at(z):
    return RB + (z - ZB) * (RT - RB) / (ZT - ZB)


def u_at(a):
    return U10 + (a - 10) * U_PER_DEG


def v_at(z):
    return 0.001 + (z - ZB) / (ZT - ZB) * 0.998


def z_at(v):
    return ZB + (v - 0.001) / 0.998 * (ZT - ZB)


# the wall's columns: across each rib (its base, its shoulders, its crown) and two across the
# panel between, as angles; their height as a share of H
texel = 1 / 256
cols = []
u0 = u_at(0)
k = math.floor((u0 - CENTRE) / PERIOD)
while True:
    c = CENTRE + k * PERIOD
    for off, h in ((-7, 0), (-4.5, 0.85), (0, 1), (4.5, 0.85), (7, 0), (16.5, 0), (26.2, 0)):
        a = (c + off * texel - U10) / U_PER_DEG + 10
        if 0 <= a < 360:
            cols.append((a, h))
    if c - u0 > 360 * U_PER_DEG:
        break
    k += 1
cols.sort()
# its rows: the foot, the ribs' rounded ends, the top; the share of the rib each has
zlo, zhi = z_at(RIB_LO), z_at(RIB_HI)
rows = [(ZB, 0), (zlo - 0.75, 0), (zlo - 0.35, 0.6), (zlo, 1), (zhi, 1), (zhi + 0.35, 0.6), (zhi + 0.75, 0), (ZT, 0)]

bm = bmesh.new()
slope = (RT - RB) / (ZT - ZB)
n = math.hypot(1, slope)
grid = []
for z, e in rows:
    ring = []
    for a, h in cols:
        ca, sa = math.cos(math.radians(a)), math.sin(math.radians(a))
        d = H * h * e
        r = r_at(z) + d / n
        ring.append(bm.verts.new((r * ca, r * sa, z - d * slope / n)))
    grid.append(ring)
uvl = bm.loops.layers.uv.verify()
nc = len(cols)
for i in range(len(rows) - 1):
    for j in range(nc):
        jj = (j + 1) % nc
        f = bm.faces.new((grid[i][j], grid[i][jj], grid[i + 1][jj], grid[i + 1][j]))
        for loop, (ri, cj) in zip(f.loops, ((i, j), (i, jj), (i + 1, jj), (i + 1, j))):
            a = cols[cj][0] + (360 if cj < j else 0)  # past the seam, the next turn
            loop[uvl].uv = (u_at(a), v_at(rows[ri][0]))
wall = kit.mesh(bm, "wall", SIDE)


def bead(rc, zc, radius, segs, sides, v0, v1):
    """A rolled ring of the side's material, round in section."""
    bm = bmesh.new()
    prof = [(rc + radius * math.cos(t), zc + radius * math.sin(t))
            for t in (math.radians(-90 + 360 * s / segs) for s in range(segs + 1))]
    kit.revolve(bm, prof, sides, uv=lambda a, row: (u_at(a), v0 + (v1 - v0) * row / segs))
    return bm


rim = kit.mesh(bead(RT + 0.22, ZT - 0.18, 0.42, 6, 48, 0.975, 0.999), "rim", SIDE)
foot = kit.mesh(bead(RB + 0.12, ZB + 0.42, 0.36, 5, 40, 0.001, 0.025), "foot", SIDE)
# the inside and the bottom, with the original's mappings: the inside wall wrapped once round
# (u 0.527 at 0 degrees), the lip under the rim, the floor and the bottom seen from above
def planar(prof):
    return lambda a, row: (0.5 + 0.0433 * prof[row][0] * math.sin(math.radians(a)),
                           0.5 - 0.0437 * prof[row][0] * math.cos(math.radians(a)))


def part(prof, label, mat, uv):
    bm = bmesh.new()
    kit.revolve(bm, prof, 48, uv=uv)
    return kit.mesh(bm, label, mat)


ZIN, ZFLOOR, RIN, RFLOOR = 34.941, 0.894, 10.347, 8.344
lip = [(RT - 0.05, ZT - 0.1), (RIN, ZIN)]
wall_in = [(RIN, ZIN), (RFLOOR, ZFLOOR)]
floor = [(RFLOOR, ZFLOOR), (0, ZFLOOR)]
under = [(0, ZB), (RB, ZB)]
inside = [part(lip, "lip", RUST, planar(lip)),
          part(wall_in, "inside", RUST, lambda a, row: (0.527 + a / 360, (0.999, 0.001)[row])),
          part(floor, "floor", RUST, planar(floor)),
          part(under, "bottom", BOTTOM, planar(under))]
kit.finish([wall, rim, foot] + inside)
