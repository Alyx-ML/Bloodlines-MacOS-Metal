"""Build the fence's top rail (models/scenery/street/barbedwire/pole) anew: a round pipe with real
walls at its open ends, one end swaged down to slip into the next rail (the original is an
eight-sided tube open at both ends, nothing inside it).

    Blender --background --python tools/blender/prop_wirerail.py -- tools/props/pole.json

Recipe: {"model": "models/scenery/street/barbedwire/pole.mdl", "method": "build"}

Measured from the original: r 2.4 about y, y -70.98 to 70.98; its picture u 2 to 0 along it
(u = (70.98 - y) / 70.98) and v 0.594 once round to 0.994, from -x toward +z.
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "galvanizeda"
L, R, WALL, SWAGE = 70.98, 2.4, 0.2, 2.12

# from the plug inside the plain end, out round its wall, along the pipe, down the swage and
# back in at the swaged end (h runs along y)
prof = [(0.0, -L + 4.0), (R - WALL, -L + 4.0), (R - WALL, -L), (R, -L), (R, L - 6.5), (SWAGE, L - 5.0),
        (SWAGE, L), (SWAGE - WALL, L), (SWAGE - WALL, L - 4.0), (0.0, L - 4.0)]
bm = bmesh.new()
kit.revolve(bm, prof, 16, uv=lambda a, row: ((L - prof[row][1]) / L, 0.594 + 0.4 * a / 360), a0=180)
bmesh.ops.rotate(bm, verts=bm.verts, cent=(0, 0, 0), matrix=Matrix.Rotation(math.radians(-90), 3, "X"))
rail = kit.mesh(bm, "rail", MAT)
kit.finish([rail], sharp=40)
