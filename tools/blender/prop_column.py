"""Build the fluted column (models/scenery/structural/pillara/pillara) anew: the shaft cut with
real flutes between fillets, lined up with the flutes painted on the picture, each stopping in a
rounded end short of the base and the capital; the base as a plinth, two tori and a scotia
rising in a cove to the shaft; the capital as an astragal, a neck, an ovolo and an abacus (the
original is a thirteen-sided tube flaring in a plain cone at each end, its flutes only painted).

    Blender --background --python tools/blender/prop_column.py -- tools/props/pillara.json

Recipe: {"model": "models/scenery/structural/pillara/pillara.mdl", "method": "build"}

Measured from the original (turned about z): the foot r 12.63 at z -46.82 narrowing to the
shaft, r 8.9, at -34.45; the shaft up to 40.21, flaring to r 11.65 at the top, 47; the picture
wrapped three times round (u -0.05 at 173 degrees, rising anticlockwise) and laid up it, v 0 at
the foot, 0.132 at the shaft's foot, 0.927 at its head and 1 at the top. The picture has five
flutes across, so fifteen round the column, their fillets' middles at u 0.133 and every 0.2
on, at 195 degrees and every 24. Every face takes the original's mapping where it lies.
"""
import math
import os
import sys

import bmesh

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "pillara"
R, Z0, Z1, Z2, Z3 = 8.9, -46.82, -34.45, 40.21, 47.0
v_at = kit.along([(12.63, Z0, 0.0), (R, Z1, 0.132), (R, Z2, 0.927), (11.65, Z3, 1.0)])


def u_of(a):  # a in degrees from 173, 0 to 360
    return -0.05 + 3 * a / 360


def turned(prof, sides, label):
    bm = bmesh.new()
    kit.revolve(bm, prof, sides, uv=lambda a, row: (u_of(a), v_at(*prof[row])), a0=173)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, MAT)


def torus(rc, zc, rad, a0, a1, n):
    return [(rc + rad * math.cos(math.radians(a0 + (a1 - a0) * k / n)),
             zc + rad * math.sin(math.radians(a0 + (a1 - a0) * k / n))) for k in range(n + 1)]


parts = []

# the base: a plinth with its arris eased, the lower torus, a fillet, the scotia, a fillet, the
# upper torus, a fillet and the cove up into the shaft
base = ([(0.0, Z0), (12.5, Z0), (12.6, Z0 + 0.1), (12.6, -44.5), (12.45, -44.38)]
        + torus(11.25, -43.3, 1.1, -80, 90, 4)
        + [(10.95, -42.15), (10.95, -41.85)]
        + [(10.95 - 0.75 * math.sin(math.radians(t)), -41.85 + 1.6 * (1 - math.cos(math.radians(t))) / 2)
           for t in range(45, 181, 45)]
        + [(10.4, -40.25)] + torus(9.75, -39.55, 0.7, -70, 90, 4)
        + [(9.45, -38.85), (9.45, -38.55)]
        + [(R + 0.55 * (1 - math.sin(math.radians(t))), -38.55 + 4.0 * (1 - math.cos(math.radians(t))))
           for t in range(30, 91, 30)]
        + [(R, Z1 + 0.15), (0.0, Z1 + 0.15)])
parts.append(turned(base, 28, "base"))

# the capital: the astragal, a fillet, the neck, a fillet, the ovolo, the abacus
cap = ([(0.0, Z2 - 0.15), (R, Z2 - 0.15), (R, Z2)] + torus(R, Z2 + 0.45, 0.45, -80, 90, 4)
       + [(R + 0.1, Z2 + 0.9), (R + 0.1, Z2 + 1.1), (8.75, Z2 + 1.15), (8.75, 43.2), (9.1, 43.25), (9.1, 43.55)]
       + [(9.1 + 1.9 * math.sin(math.radians(t)), 43.55 + 2.0 * (1 - math.cos(math.radians(t))) ** 0.8)
          for t in range(30, 91, 20)]
       + [(11.0, 45.62), (11.6, 45.65), (11.65, 45.72), (11.65, Z3 - 0.08), (11.57, Z3), (0.0, Z3)])
parts.append(turned(cap, 28, "capital"))

# the shaft: fifteen flutes between fillets, the flutes dying out in rounded ends
FLUTES, FILLET, DEPTH = 15, 0.3, 0.55  # the fillet as a share of each flute's pitch
across = [-FILLET / 2, FILLET / 2] + [FILLET / 2 + (1 - FILLET) * k / 6 for k in range(1, 6)]
STOP = 1.1  # how far the flutes' ends run, from full depth to none
rows = [(Z1, 0.0)] + [(Z1 + STOP * (1 - math.cos(math.radians(t))), math.sin(math.radians(t))) for t in (40, 90)]
rows += [(Z2 - (z - Z1), d) for z, d in reversed(rows)]
bm = bmesh.new()
uvl = bm.loops.layers.uv.verify()
grid = []
for z, depth in rows:
    ring = []
    for f in range(FLUTES):
        for s in across:
            a = 22 + 24 * (f + s)  # degrees from 173: the first fillet's middle at 195
            t = (s - FILLET / 2) / (1 - FILLET)
            r = R - (DEPTH * depth * math.sin(math.pi * t) if 0 < t < 1 else 0.0)
            ring.append((bm.verts.new((r * math.cos(math.radians(173 + a)), r * math.sin(math.radians(173 + a)), z)), a))
    grid.append(ring)
# the last column closes on the first, a turn on
for ring in grid:
    v0, a0 = ring[0]
    ring.append((bm.verts.new(v0.co.copy()), a0 + 360))
for r0, r1 in zip(grid, grid[1:]):
    for j in range(len(r0) - 1):
        f = bm.faces.new((r0[j][0], r0[j + 1][0], r1[j + 1][0], r1[j][0]))
        for loop in f.loops:
            a = next(a for v, a in r0 + r1 if v is loop.vert)
            loop[uvl].uv = (u_of(a), v_at(R, loop.vert.co.z))
parts.append(kit.mesh(bm, "shaft", MAT))  # wound outward as built

kit.finish(parts, sharp=40)
