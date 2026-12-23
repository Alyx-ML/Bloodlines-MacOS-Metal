"""Build the slatted street bin (models/scenery/street/piertrash/piertrash) anew: the can as real
slats between a foot band and a head band, the bag inside showing through the gaps (the original
paints the gaps on a solid fourteen-sided wall); the flared top as real slats on the same lines
(the original's are cut out of its picture), rising to a rolled rim.

    Blender --background --python tools/blender/prop_piertrash.py -- tools/props/piertrash.json

Recipe: {"model": "models/scenery/street/piertrash/piertrash.mdl", "method": "build"}

Measured from the original (turned about z): the can r 11.7, z -18.7 to 12.14, its picture
wrapped four times round (u -0.146 at 167 degrees, rising anticlockwise) and laid up it, v 0 to
1; eight slats to the picture's width, the gaps' middles a pixel short of every sixteenth of
its 128, a third of the pitch wide; the head band from v 0.914 up, the foot band to v 0.094.
The top flares from r 11.7 at 12.15 through 12.51 at 14.13 to 14.52 at 18.2, the rim out to
15.7, the top 18.73; its picture (u as the can's, v 0 at the foot, 0.3, 0.918 and 1 up it) has
its gaps on the same lines. The bag (piertrashinsd) is the original's, kept as it is.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
CAN, TOP, BAG = "piertrash", "piertrashtp", "piertrashinsd"
SIDES = 36
PITCH = 360 / 32  # degrees a slat and its gap take
SLAT = 0.62  # of the pitch, inside the picture's opaque slat


def u_of(a):  # a in degrees from 167
    return -0.146 + 4 * a / 360


def can_v(r, z):
    return min(max((z + 18.7) / 30.84, 0.0), 1.0)


top_v = kit.along([(11.7, 12.15, 0.0), (12.51, 14.13, 0.3), (14.52, 18.2, 0.918), (15.25, 18.73, 1.0)])


def turned(loop, label, mat, v_at):
    """A closed (r, z) section turned round, mapped as the original's wall."""
    prof = loop + loop[:1]
    bm = bmesh.new()
    kit.revolve(bm, prof, SIDES, uv=lambda a, row: (u_of(a), v_at(*prof[row])), a0=167)
    return kit.mesh(bm, label, mat)


def slats(stations, label, mat, v_at, t=0.3):
    """Thirty-two bars along a path of (r, z) stations, their outer face at the path, eased."""
    bm = bmesh.new()
    uvl = bm.loops.layers.uv.verify()
    ease = 0.06
    for k in range(32):
        ac = 18.06 + PITCH * k  # degrees from 167: the slats' middles between the painted gaps
        half = PITCH * SLAT / 2
        rings = []
        for i, (r, z) in enumerate(stations):
            p0, p1 = stations[max(i - 1, 0)], stations[min(i + 1, len(stations) - 1)]
            dr, dz = p1[0] - p0[0], p1[1] - p0[1]
            ln = math.hypot(dr, dz)
            nr, nz = dz / ln, -dr / ln  # outward
            de = math.degrees(ease / r)
            sec = [(-half, -t), (half, -t), (half, -ease), (half - de, 0.0), (-half + de, 0.0), (-half, -ease)]
            ring = []
            for da, off in sec:
                a = ac + da
                rr, zz = r + off * nr, z + off * nz
                v = bm.verts.new((rr * math.cos(math.radians(167 + a)), rr * math.sin(math.radians(167 + a)), zz))
                ring.append((v, a))
            rings.append(ring)
        for r0, r1 in zip(rings, rings[1:]):
            for j in range(6):
                jj = (j + 1) % 6
                f = bm.faces.new((r0[j][0], r0[jj][0], r1[jj][0], r1[j][0]))
                for loop in f.loops:
                    a = next(a for v, a in r0 + r1 if v is loop.vert)
                    co = loop.vert.co
                    loop[uvl].uv = (u_of(a), v_at(math.hypot(co.x, co.y), co.z))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


can, top = [], []
# the foot band, its top edge rounded
can.append(turned([(11.35, -18.7), (11.66, -18.7), (11.72, -18.62), (11.72, -15.98), (11.66, -15.85),
                   (11.52, -15.8), (11.35, -15.8)], "foot", CAN, can_v))
# the slats of the can, their ends in the bands
can.append(slats([(11.7, -15.9), (11.7, 9.55)], "slat", CAN, can_v))
# the head band, running up into the flare
can.append(turned([(11.35, 9.45), (11.52, 9.45), (11.66, 9.5), (11.72, 9.62), (11.72, 12.15), (11.9, 12.6),
                   (11.84, 12.7), (11.62, 12.66), (11.42, 12.25), (11.35, 12.0)], "head", CAN, can_v))
# the flare's slats, up under the rim
top.append(slats([(11.86, 12.5), (12.51, 14.13), (13.5, 16.1), (14.85, 18.05)], "flare", TOP, top_v))
# the rim, rolled
rim = [(15.2 + 0.47 * math.cos(math.radians(a)), 18.28 + 0.47 * math.sin(math.radians(a))) for a in range(-90, 270, 45)]
top.append(turned(rim, "rim", TOP, top_v))

# the bag, the original's
bag = ctx.sources[BAG].data.copy()
bm = bmesh.new()
bm.from_mesh(bag)
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the game's winding, as Blender's
bag_ob = kit.mesh(bm, "bag", BAG)
kit.bpy.context.view_layer.objects.active = bag_ob
kit.bpy.ops.mesh.customdata_custom_splitnormals_clear()

kit.finish(can + top + [bag_ob], sharp=40)
