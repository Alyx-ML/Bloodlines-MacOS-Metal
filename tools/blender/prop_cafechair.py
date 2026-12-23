"""Build the cafe chair (models/scenery/furniture/chaircafe/chaircafe) anew: its bent steel frame
as round tubes with smooth bends, following the original's own tubes, and a round seat: a
steel tray with a rolled rim holding a padded cushion.

    Blender --background --python tools/blender/prop_cafechair.py -- tools/props/chaircafe.json

Recipe: {"model": "models/scenery/furniture/chaircafe/chaircafe.mdl", "method": "build"}

The original's frame is seven five- and six-sided tubes (the back hoop with its two back legs,
the two front legs running back under the seat, the four back spindles). Each tube's rings
are found by walking in from one open end (the points one edge further in are the next
ring); their middles are its centre line, their spread its radius. The new tube follows that
line, its corners cut twice so the bends run smooth, twelve sides round. The frame texture
runs along the tube in u (0 to 1 over its length) and round it in v, as the original's does.
The seat is a 16-sided disc: a tray (z 18.96 to 20.65, radius 12.34), a flat dark step in to
radius 11.25 and a cushion rising to 21.21; the new one keeps its mappings (the tray's side
wrapped once round the texture's dark strip, the cushion and the bottom projected).
"""
import math
import os
import sys
from collections import defaultdict

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
FRAME, SEAT = "chaircafe", "chaircafeseat"
SIDES = 12

# the frame's tubes, each a chain of rings from one end to the other
bm = bmesh.new()
bm.from_mesh(ctx.sources[FRAME].data)
key = lambda co: tuple(round(c, 2) for c in co)  # noqa: E731
adj, count = defaultdict(set), defaultdict(int)
for e in bm.edges:
    a, b = key(e.verts[0].co), key(e.verts[1].co)
    adj[a].add(b)
    adj[b].add(a)
    count[frozenset((a, b))] += len(e.link_faces)
pos = {key(v.co): v.co.copy() for v in bm.verts}
bm.free()
open_ends = {k for edge, n in count.items() if n == 1 for k in edge}


def loose_parts():
    seen, out = set(), []
    for k0 in pos:
        if k0 in seen:
            continue
        group, todo = set(), [k0]
        seen.add(k0)
        while todo:
            k = todo.pop()
            group.add(k)
            for w in adj[k] - seen:
                seen.add(w)
                todo.append(w)
        out.append(group)
    return out


def rings(group):
    """The tube's rings, walking in from its open end lowest down (or its first)."""
    ends = [k for k in group if k in open_ends]
    start = min(ends, key=lambda k: (round(pos[k].z, 1), pos[k].y))
    ring = {start}
    todo = [start]
    while todo:  # the whole open end the start lies on
        k = todo.pop()
        for w in adj[k]:
            if w in open_ends and w not in ring and frozenset((k, w)) in count and count[frozenset((k, w))] == 1:
                ring.add(w)
                todo.append(w)
    out, done = [ring], set(ring)
    while True:
        nxt = {w for k in out[-1] for w in adj[k]} - done
        if not nxt:
            return out
        out.append(nxt)
        done |= nxt


def smooth(points):
    """Corners cut twice, then the points on straight runs dropped."""
    pts = kit.chaikin([tuple(p) for p in points], 2)
    pts = [Vector(p) for p in pts]
    keep = [pts[0]]
    for i in range(1, len(pts) - 1):
        a = (pts[i] - keep[-1]).normalized()
        b = (pts[i + 1] - pts[i]).normalized()
        if a.angle(b, 0) > math.radians(7) or (pts[i] - keep[-1]).length > 6:
            keep.append(pts[i])
    keep.append(pts[-1])
    return keep


def tube(centre, radius, label):
    """A round tube along a centre line, capped at both ends; its frames turn as little as
    they can along the line (rotation minimising), starting from the line's sideways."""
    n = len(centre)
    tang = [(centre[min(i + 1, n - 1)] - centre[max(i - 1, 0)]).normalized() for i in range(n)]
    up = Vector((0, 0, 1)) if abs(tang[0].z) < 0.9 else Vector((1, 0, 0))
    normal = [tang[0].cross(up).normalized()]
    for i in range(1, n):  # double reflection
        v1 = centre[i] - centre[i - 1]
        c1 = v1.dot(v1)
        r = normal[-1] - (2 / c1) * v1.dot(normal[-1]) * v1
        t = tang[i - 1] - (2 / c1) * v1.dot(tang[i - 1]) * v1
        v2 = tang[i] - t
        c2 = v2.dot(v2)
        normal.append((r - (2 / c2) * v2.dot(r) * v2 if c2 > 1e-12 else r).normalized())
    length = [0.0]
    for p, q in zip(centre, centre[1:]):
        length.append(length[-1] + (q - p).length)
    bm = bmesh.new()
    uvl = bm.loops.layers.uv.verify()
    grid = []
    for i in range(n):
        b = tang[i].cross(normal[i])
        grid.append([bm.verts.new(centre[i] + radius * (math.cos(a) * normal[i] + math.sin(a) * b))
                     for a in (2 * math.pi * j / SIDES for j in range(SIDES))])
    for i in range(n - 1):
        for j in range(SIDES):
            jj = (j + 1) % SIDES
            f = bm.faces.new((grid[i][j], grid[i][jj], grid[i + 1][jj], grid[i + 1][j]))
            for loop, (ri, cj) in zip(f.loops, ((i, j), (i, j + 1), (i + 1, j + 1), (i + 1, j))):
                loop[uvl].uv = (length[ri] / length[-1], -0.219 + cj / SIDES)
    for ring in (list(reversed(grid[0])), grid[-1]):  # the ends, flat
        f = bm.faces.new(ring)
        for loop in f.loops:
            loop[uvl].uv = (0.5, 0.28)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, FRAME)


parts = []
for group in loose_parts():
    rs = rings(group)
    centre = [sum((pos[k] for k in r), Vector()) / len(r) for r in rs]
    radius = sum((pos[k] - c).length for r, c in zip(rs, centre) for k in r) / sum(len(r) for r in rs)
    # the open ends sit on the floor or in another tube: the line kept to its ends' middles
    line = smooth(centre)
    print(f"tube: {len(group)} points, {len(rs)} rings, radius {radius:.2f}, {len(line)} along")
    parts.append(tube(line, radius * 0.92, "tube"))

# the seat, 36 round, in pieces by mapping: the bottom, the tray's side with its rolled rim,
# the flat dark step and the cushion
RT, ZB, ZR, RC = 12.34, 18.96, 20.65, 11.3  # the tray's radius, bottom and rim; the cushion's foot


def planar(u0, ku, v0, kv):
    return lambda r, z, s, c: (u0 + ku * r * s, v0 + kv * r * c)


side = [(RT - 0.5, ZB), (RT - 0.12, ZB + 0.08), (RT, ZB + 0.4), (RT, ZR - 0.45), (RT + 0.08, ZR - 0.18),
        (RT - 0.05, ZR + 0.02), (RT - 0.35, ZR + 0.06)]
arc = [0.0]
for (r0, z0), (r1, z1) in zip(side, side[1:]):
    arc.append(arc[-1] + math.hypot(r1 - r0, z1 - z0))
pieces = [
    ([(0, ZB), (RT - 0.5, ZB)], planar(1.025, -0.0108, -0.677, -0.0109)),
    (side, None),
    ([(RT - 0.35, ZR + 0.06), (RC, ZR)], lambda r, z, s, c: (0.5 + 0.5 * s, 0.086 + 0.04 * (RT - 0.35 - r) / (RT - 0.35 - RC))),
    ([(RC, ZR), (11.12, ZR + 0.1), (10.98, ZR + 0.32), (10.85, 21.0), (10.55, 21.2), (9.6, 21.33), (6.0, 21.42),
      (0, 21.46)], planar(1.524, 0.0379, 0.567, -0.0379)),
]
for prof, f in pieces:
    def uv(a, row, prof=prof, f=f):
        r, z = prof[row]
        if f is None:  # the side: round the dark strip once, up it by the arc
            return 2.71 + a / 360, 0.015 + 0.062 * arc[row] / arc[-1]
        return f(r, z, math.sin(math.radians(a)), math.cos(math.radians(a)))
    bm = bmesh.new()
    kit.revolve(bm, prof, 36, uv=uv)
    parts.append(kit.mesh(bm, "seat", SEAT))
kit.finish(parts, sharp=40)
