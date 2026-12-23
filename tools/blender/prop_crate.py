"""Build the breakable wooden crates (models/scenery/structural/warehouse/break_crate and
break_crate_small) anew: each side a row of separate planks with gaps between them where the
texture paints its seams, a frame of boards round the edge butted at the corners as a real
crate's are, and the cross board, every board's edges eased, round a solid core.

    Blender --background --python tools/blender/prop_crate.py -- tools/props/break_crate.json

Recipe: {"model": "models/scenery/structural/warehouse/break_crate.mdl", "method": "build"}

The original is a cube (half size 18.45, the small one 15.0: the same model scaled) whose
sides are a flat panel 1.01 below a frame of boards 5.25 wide, with a cross board 4.36 wide
over each panel, all on one texture (break_crate1, only these two crates use it). The planks
run the way the texture's grain does (up its v); their gaps sit on the darkest lines across
each panel's picture. Every new face takes the mapping of the original's face nearest it
facing its way, carried across that face's plane (prop_kit.plane_uvs), so the picture lands
as it did and the new faces are not stretched: no new texture.
"""
import os
import random
import sys

import bmesh
import bpy
import numpy as np
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "break_crate1"
H = max(abs(c) for v in ctx.orig.data.vertices for c in v.co)  # the half size
s = H / 18.45
P, W = 17.44 * s, (18.45 - 13.22) * s  # the panel's depth; the frame boards' width
GAP, DEEP = 0.32 * s, 16.95 * s  # between the planks; the planks' backs
PRIO = (0, 1, 2)  # at a corner the top and bottom boards run over the front and back, those over the sides
rng = random.Random(7)

# the cross boards, as the original has them: each its face (axis, sign) and its box
crosses = []
seen = set()
bm = bmesh.new()
bm.from_mesh(ctx.orig.data)
bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=0.01)  # the UV seams' split points joined
for f0 in bm.faces:
    if f0 in seen:
        continue
    piece, todo = set(), [f0]
    seen.add(f0)
    while todo:
        f = todo.pop()
        piece.add(f)
        for e in f.edges:
            for g in e.link_faces:
                if g not in seen:
                    seen.add(g)
                    todo.append(g)
    pts = [v.co.copy() for f in piece for v in f.verts]
    lo = Vector([min(p[i] for p in pts) for i in range(3)])
    hi = Vector([max(p[i] for p in pts) for i in range(3)])
    if len(piece) <= 8:
        ax = max(range(3), key=lambda i: min(abs(lo[i]), abs(hi[i])))
        crosses.append((ax, 1 if hi[ax] > 0 else -1, lo, hi))
bm.free()
picture = bpy.data.images.load(os.path.join(kit.ROOT, "build", "props", ctx.rel, MAT + ".png"))
PX = np.array(picture.pixels[:]).reshape(picture.size[1], picture.size[0], 4)[:, :, :3].mean(axis=2)
planes = kit.Planes(MAT)


def point(ax, sg, a_ax, a, b_ax, b, depth):
    p = Vector((0, 0, 0))
    p[ax], p[a_ax], p[b_ax] = sg * depth, a, b
    return p


def box(lo, hi, label, ease):
    bm = bmesh.new()
    vs = bmesh.ops.create_cube(bm, size=1)["verts"]
    for v in vs:
        v.co = Vector([lo[i] if v.co[i] < 0 else hi[i] for i in range(3)])
    if ease:
        bmesh.ops.bevel(bm, geom=list(bm.edges), offset=ease, segments=1, affect="EDGES", clamp_overlap=True)
    return kit.mesh(bm, label, MAT)


def shade(tri, q):
    u, v = kit.Planes.uv_at(tri, q)
    h, w = PX.shape
    return PX[int((v % 1) * h) % h, int((u % 1) * w) % w]


parts = []
for ax in range(3):
    for sg in (1, -1):
        normal = Vector((0, 0, 0))
        normal[ax] = sg
        others = [i for i in range(3) if i != ax]
        cross = next(c for c in crosses if c[0] == ax and c[1] == sg)
        # the planks run up the texture's v: the face's axis along which v changes most
        tri = planes.nearest(point(ax, sg, others[0], 8 * s, others[1], 8 * s, P), normal)
        dv = [abs(kit.Planes.uv_at(tri, point(ax, sg, others[0], 1 if i == 0 else 0, others[1],
                                              1 if i == 1 else 0, P)).y - kit.Planes.uv_at(tri, point(ax, sg, others[0], 0, others[1], 0, P)).y)
              for i in range(2)]
        b_ax = others[dv.index(max(dv))]  # along the planks
        a_ax = others[1 - dv.index(max(dv))]  # across them
        inner = H - W
        cross_lo, cross_hi = cross[2], cross[3]
        cross_across = cross_hi[a_ax] - cross_lo[a_ax] < cross_hi[b_ax] - cross_lo[b_ax]  # it runs along the planks
        # the seams: the darkest lines across the panel's picture (one mapping), at least 4.2 apart
        prof = []
        for i in range(int(2 * (inner - 0.6 * s) / (0.1 * s)) + 1):
            a = -(inner - 0.6 * s) + i * 0.1 * s
            if cross_across and cross_lo[a_ax] - 0.4 * s < a < cross_hi[a_ax] + 0.4 * s:
                continue
            bs = [b for b in np.linspace(-inner + s, inner - s, 40)
                  if cross_across or not (cross_lo[b_ax] - 0.3 * s < b < cross_hi[b_ax] + 0.3 * s)]
            prof.append((a, sum(shade(tri, point(ax, sg, a_ax, a, b_ax, b, P)) for b in bs) / len(bs)))
        smooth = [(a, sum(d for a2, d in prof if abs(a2 - a) <= 0.25 * s) / sum(1 for a2, _ in prof if abs(a2 - a) <= 0.25 * s))
                  for a, _ in prof]
        seams = []
        for a, d in sorted(smooth, key=lambda x: x[1]):
            if len(seams) == 4:
                break
            if all(abs(a - b) >= 4.2 * s for b in seams) and abs(a) <= inner - 2.5 * s:
                seams.append(a)
        seams.sort()
        print(f"face {'xyz'[ax]}{'+' if sg > 0 else '-'}: planks along {'xyz'[b_ax]}, seams at",
              [round(a / s, 1) for a in seams])
        # the planks
        edges = [-inner - 0.3 * s] + seams + [inner + 0.3 * s]
        for a0, a1 in zip(edges, edges[1:]):
            top = P + rng.uniform(-0.09, 0.02) * s
            lo, hi = point(ax, sg, a_ax, a0 + GAP / 2, b_ax, -inner - 0.3 * s, DEEP), point(ax, sg, a_ax, a1 - GAP / 2, b_ax, inner + 0.3 * s, top)
            parts.append(box(Vector(map(min, lo, hi)), Vector(map(max, lo, hi)), "plank", 0.12 * s))
        # the frame: boards along one way full length, the others between them; at the crate's
        # edges the face first in PRIO runs over the other's board
        full = min(others, key=lambda i: PRIO[i])
        for l_ax in others:
            m_ax = others[0] if l_ax == others[1] else others[1]
            reach_m = H if PRIO[ax] > PRIO[m_ax] else P
            reach_l = (H if PRIO[ax] > PRIO[l_ax] else P) if l_ax == full else inner
            for side in (1, -1):
                lo, hi = Vector((0, 0, 0)), Vector((0, 0, 0))
                lo[ax], hi[ax] = sorted((sg * P, sg * H))
                lo[m_ax], hi[m_ax] = sorted((side * inner, side * reach_m))
                lo[l_ax], hi[l_ax] = -reach_l, reach_l
                parts.append(box(lo, hi, "frame", 0.22 * s))
        parts.append(box(cross_lo, cross_hi, "cross", 0.2 * s))

# a solid core under the planks and boards, so no gap looks through the crate
c = DEEP + 0.05 * s
parts.append(box(Vector((-c, -c, -c)), Vector((c, c, c)), "core", 0.0))
for ob in parts:
    kit.plane_uvs(ob)
kit.finish(parts, sharp=40)
