"""Build the brass hotel bin (models/scenery/furniture/trashcan/fancy_trashcan) anew: round, its
four hoops raised where the texture paints them, a smooth domed top and a rolled lip round
the opening, and the bag liner inside.

    Blender --background --python tools/blender/prop_fancytrash.py -- tools/props/fancy_trashcan.json

Recipe: {"model": "models/scenery/furniture/trashcan/fancy_trashcan.mdl", "method": "build"}

The original's brass wall (radius 10.736, z -18.192 to 15.051) wraps the texture twice round
(u 0.5 + angle/180) with v rising 0.02825 a unit; the texture's hoops are its four bands between
dark lines (texel rows 27-62, 175-209, 278-313 and 390-424 of 512). The band above the wall,
the domed top and the opening each have their own wrap; every new point takes the v of the
nearest point of the original's piece it belongs to (prop_kit.along), so the pictures land
where they did. The bottom and the liner's floor keep the original's flat mappings.
"""
import math
import os
import sys

import bmesh

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
BRASS, BAG = "brass01", "piertrashinsd"
SIDES = 32
R, H = 10.736, 0.22  # the wall, and how far the hoops stand out


def wrap(u10, per_deg):
    return lambda a: u10 + (a - 10) * per_deg


def part(prof, label, mat, u, piece):
    bm = bmesh.new()
    v_at = kit.along(piece)
    kit.revolve(bm, prof, SIDES, uv=lambda a, row: (u(a), v_at(*prof[row])))
    return kit.mesh(bm, label, mat)


def disc(r, z, label, mat, u0, ku, v0, kv):
    """A flat disc mapped from below or above: u = u0 + ku y, v = v0 + kv x."""
    bm = bmesh.new()
    prof = [(0, z), (r, z)] if mat == BRASS else [(r, z), (0, z)]  # the bottom faces down
    kit.revolve(bm, prof, SIDES, uv=lambda a, row: (u0 + ku * prof[row][0] * math.sin(math.radians(a)),
                                                    v0 + kv * prof[row][0] * math.cos(math.radians(a))))
    return kit.mesh(bm, label, mat)


def z_of_row(row):  # a texel row of the wall's texture, as a height on the wall
    return -18.192 + ((1 - row / 512) - 0.061) / 0.939 * 33.243


wall = kit.chaikin([(9.469, -20.096), (10.444, -19.219), (10.736, -18.192)], 1)
for lo, hi in ((424, 390), (313, 278), (209, 175), (62, 27)):
    zlo, zhi = z_of_row(lo), z_of_row(hi)
    wall += [(R, zlo - 0.1), (R + H, zlo + 0.08), (R + H, zhi - 0.08), (R, zhi + 0.1)]
wall.append((R, 15.051))
dome = kit.chaikin([(10.736, 16.136), (10.62, 17.1), (9.92, 17.788), (8.532, 19.17), (7.0, 19.95), (6.15, 20.05)], 1)
lip = [(6.15, 20.05)] + kit.chaikin([(5.95, 20.14), (5.78, 19.95), (5.85, 19.4), (5.919, 17.0), (10.079, 15.41)], 1)
parts = [
    part(wall, "wall", BRASS, wrap(0.556, 1 / 180),
         [(9.469, -20.096, 0.0), (10.444, -19.219, 0.028), (10.736, -18.192, 0.061), (10.736, 15.051, 1.0)]),
    part([(R, 15.051), (R, 16.136)], "band", BRASS, wrap(0.934, 1 / 180),
         [(10.736, 15.051, -0.004), (10.736, 16.136, 0.15)]),
    part(dome, "dome", BRASS, wrap(0.58, 0.0084),
         [(10.736, 16.136, -0.003), (9.92, 17.788, 0.134), (8.532, 19.17, 0.25), (5.919, 20.096, 0.327)]),
    part(lip, "lip", BRASS, wrap(0.556, 1 / 180),
         [(5.919, 20.096, 1.0), (5.919, 17.0, 0.85), (10.079, 15.41, 0.706)]),
    disc(9.469, -20.096, "bottom", BRASS, 0.518, 0.0233, -2.025, 0.0177),
    part([(10.079, 15.41), (10.079, -17.806)], "liner", BAG, wrap(0.528, 1 / 360),
         [(10.079, -17.806, -0.004), (10.079, 15.41, 0.957)]),
    disc(10.079, -17.806, "floor", BAG, 0.5, 0.01733, 1.418, -0.01754),
]
kit.finish(parts)
