"""Build the chain-link fence post (models/scenery/street/fencepost) anew: the post a round pipe,
its dome cap sleeved over the top with a lip and a bead round its foot and its crown turned
smooth (the original is an eight-sided post under an eight-sided cap with a flat-topped dome).

    Blender --background --python tools/blender/prop_fencepost.py -- tools/props/fencepost.json

Recipe: {"model": "models/scenery/street/fencepost/fencepost.mdl", "method": "build"}

Measured from the original: the post r 2.4 about z from -88.85 to 53.17, the cap r 2.68 from
53.17 to 57.83, its dome in to r 1.9 at 58.99 and up to 59.57.
"""
import os
import sys

import bmesh

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "galvanizeda"


def turned(label, prof, sides):
    bm = bmesh.new()
    kit.revolve(bm, prof, sides)
    bm.loops.layers.uv.verify()
    ob = kit.mesh(bm, label, MAT)
    kit.plane_uvs(ob)
    return ob


parts = [
    turned("post", [(2.4, -88.85), (2.4, 54.0)], 12),
    turned("cap", [(2.4, 52.9), (2.6, 52.9), (2.9, 53.08), (3.05, 53.42), (3.05, 53.78), (2.86, 54.08), (2.8, 57.45),
                   (2.72, 58.0), (2.48, 58.65), (2.02, 59.15), (1.25, 59.48), (0.0, 59.6)], 16),
]
kit.finish(parts, sharp=40)
