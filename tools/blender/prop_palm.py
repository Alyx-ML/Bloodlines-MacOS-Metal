"""Build the street palm tree (models/scenery/plants/palmtree/palmtree) anew: each of its nine
fronds a smoothly arched leaf folded into a shallow V along its spine, its leaflets lifting
from the spine and dipping at their tips, and the trunk a smooth curve instead of three
straight runs with kinks between them.

    Blender --background --python tools/blender/prop_palm.py -- tools/props/palmtree.json

Recipe: {"model": "models/scenery/plants/palmtree/palmtree.mdl", "method": "build", "jointed": true}

The tree is jointed: the trunk is bone 0 and each frond its own bone (1 to 9) so it sways in
the wind; the game gives each new point the bones of the original's nearest point
(prop_remodel.c), so every new frond lies close over its own original and the fronds are
not added to (a frond between two would be torn between their bones).

Each original frond is a flat card of 22 points carrying the leaf picture (the texture's top
quarter, v 0.75 at the leaf's foot to 1 at its tip, the spine at u 0.40). Its surface is
fitted as p(u, v) = S(v) + (u - 0.40) L(v), the spine S a cubic and the sideways L a quadratic
in v (least squares over its points), and the new frond is that surface on a finer grid
(nine rows, five columns), its sides raised along the frond's upper normal into a V that dips
again towards the leaflets' tips. Its UVs are the grid's own (u, v), so the picture lies
as it did. The trunk between its foot (z -86) and the crown (z 208) is rebuilt through the
original's four rings of twelve points, Catmull-Rom between them, six rows to each run, its
texture tiling as the original's does (v 0.25 to 0.75 each run); the foot and the crown stay.
"""
import math
import os
import sys
from collections import defaultdict

import bmesh
import bpy
import numpy as np
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "palmtree"
U0 = 0.40  # the leaf picture's spine
COLS = [0.0, 0.2, U0, 0.6, 0.8, 0.99]
ROWS = 10
FOLD, DIP = 0.42, 0.016  # the V: rise per unit out from the spine, and its fall towards the leaflets' tips
RUN_ROWS = 6

src = ctx.orig.data
uvl = src.uv_layers.active.data
# the original's corners: position, UV and its loose piece (points at one place are one)
key = lambda co: tuple(round(c, 2) for c in co)  # noqa: E731
par = {}


def find(a):
    while par.setdefault(a, a) != a:
        a = par[a]
    return a


for p in src.polygons:
    ks = [key(src.vertices[v].co) for v in p.vertices]
    for k in ks[1:]:
        par[find(k)] = find(ks[0])
pieces = defaultdict(list)
for p in src.polygons:
    pieces[find(key(src.vertices[p.vertices[0]].co))].append(p)


def corners(polys):
    return [(src.vertices[src.loops[i].vertex_index].co.copy(), uvl[i].uv.copy())
            for p in polys for i in p.loop_indices]


fronds = [polys for polys in pieces.values() if all(uv.y >= 0.749 for _, uv in corners(polys))]
trunk = max(pieces.values(), key=len)
print(f"{len(fronds)} fronds, trunk of {len(trunk)} triangles")


def frond(polys):
    pts = corners(polys)
    t = np.array([(uv.y - 0.75) / 0.25 for _, uv in pts])
    s = np.array([uv.x - U0 for _, uv in pts])
    basis = np.stack([np.ones_like(t), t, t * t, t ** 3, s, s * t, s * t * t], axis=1)
    coef, *_ = np.linalg.lstsq(basis, np.array([tuple(p) for p, _ in pts]), rcond=None)

    def spine(tt):
        return Vector(coef[0] + coef[1] * tt + coef[2] * tt * tt + coef[3] * tt ** 3)

    def side(tt):
        return Vector(coef[4] + coef[5] * tt + coef[6] * tt * tt)

    # the frond's upper side: the original's own facing, turned upward
    n_orig = sum(((src.vertices[p.vertices[1]].co - src.vertices[p.vertices[0]].co).cross(
        src.vertices[p.vertices[2]].co - src.vertices[p.vertices[0]].co) for p in polys), Vector())
    bm = bmesh.new()
    layer = bm.loops.layers.uv.verify()
    grid = []
    for r in range(ROWS):
        tt = r / (ROWS - 1)
        d_spine = (spine(min(tt + 0.01, 1)) - spine(max(tt - 0.01, 0))).normalized()
        lat = side(tt)
        up = d_spine.cross(lat).normalized()
        if up.z < 0:
            up = -up
        row = []
        for u in COLS:
            d = abs(u - U0) * lat.length  # out from the spine
            lift = (FOLD * d - DIP * d * d) * (1 - 0.5 * tt)
            row.append(bm.verts.new(spine(tt) + (u - U0) * lat + up * lift))
        grid.append(row)
    for r in range(ROWS - 1):
        for c in range(len(COLS) - 1):
            f = bm.faces.new((grid[r][c], grid[r][c + 1], grid[r + 1][c + 1], grid[r + 1][c]))
            for loop, (rr, cc) in zip(f.loops, ((r, c), (r, c + 1), (r + 1, c + 1), (r + 1, c))):
                loop[layer].uv = (COLS[cc], 0.75 + 0.249 * rr / (ROWS - 1))
    # facing as the original's (its winding is the game's, reversed here, as finish() reverses ours)
    bm.normal_update()
    mine = sum((f.normal * f.calc_area() for f in bm.faces), Vector())
    if mine.dot(-n_orig) < 0:
        bmesh.ops.reverse_faces(bm, faces=bm.faces)
    return kit.mesh(bm, "frond", MAT)


parts = [frond(polys) for polys in fronds]

# the trunk: its runs between the foot and the crown rebuilt; the rest kept as it is
Z0, Z1 = -87.0, 209.0
band = [p for p in trunk if all(Z0 <= src.vertices[v].co.z <= Z1 and 0.24 <= uvl[i].uv.y <= 0.76
                                for v, i in zip(p.vertices, p.loop_indices))]
band_set = set(band)
ring_pts = defaultdict(dict)  # the rings by height: position by place, with their u
for p in band:
    for v, i in zip(p.vertices, p.loop_indices):
        co = src.vertices[v].co
        ring_pts[round(co.z / 6)][key(co)] = (co.copy(), uvl[i].uv.copy())
rings = []
for zk in sorted(ring_pts):
    if rings and zk - rings[-1][0] <= 1:  # one tilted ring split over two heights
        rings[-1][1].update(ring_pts[zk])
    else:
        rings.append([zk, dict(ring_pts[zk])])
rings = [list(r[1].values()) for r in rings]
print("trunk rings:", [(len(r), round(sum(p.z for p, _ in r) / len(r), 1)) for r in rings])


def ordered(ring):
    c = sum((p for p, _ in ring), Vector()) / len(ring)
    return sorted(ring, key=lambda q: math.atan2(q[0].y - c.y, q[0].x - c.x))


rings = [ordered(r) for r in rings]
n = len(rings[0])
assert all(len(r) == n for r in rings), "the trunk's rings differ in their points"
# the columns' u round the trunk, from the foot's ring, increasing; the texture goes three
# times round (0.25 a column), so the seam closes at +3
U_TURN = 3.0
us = [uv.x for _, uv in rings[0]]
for j in range(1, n):
    while us[j] < us[j - 1]:
        us[j] += U_TURN


def catmull(p0, p1, p2, p3, t):
    return 0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t * t
                  + (-p0 + 3 * p1 - 3 * p2 + p3) * t ** 3)


bm = bmesh.new()
layer = bm.loops.layers.uv.verify()
k = len(rings)
grid, vrow = [], []
for seg in range(k - 1):
    for r in range(RUN_ROWS + (1 if seg == k - 2 else 0)):
        t = r / RUN_ROWS
        row = []
        for j in range(n):
            ctrl = [rings[max(0, min(k - 1, seg + d))][j][0] for d in (-1, 0, 1, 2)]
            if seg == 0:
                ctrl[0] = 2 * ctrl[1] - ctrl[2]
            if seg == k - 2:
                ctrl[3] = 2 * ctrl[2] - ctrl[1]
            row.append(bm.verts.new(catmull(*ctrl, t)))
        grid.append(row)
        vrow.append((seg, t))
for i in range(len(grid) - 1):
    seg = vrow[i][0]
    for j in range(n):
        jj = (j + 1) % n
        f = bm.faces.new((grid[i][j], grid[i][jj], grid[i + 1][jj], grid[i + 1][j]))
        for loop, (ri, cj) in zip(f.loops, ((i, j), (i, j + 1), (i + 1, j + 1), (i + 1, j))):
            s_, t_ = vrow[ri]
            t_ = 1.0 if s_ != seg else t_  # the run's top row, as this run sees it
            u = us[cj] if cj < n else us[0] + U_TURN
            loop[layer].uv = (u, 0.25 + 0.496 * t_)
bm.normal_update()
mids = [sum((v.co for v in row), Vector()) / n for row in grid]
out_dir = sum(f.normal.dot(f.calc_center_median() - mids[min(range(len(mids)), key=lambda i: abs(mids[i].z - f.calc_center_median().z))])
              for f in bm.faces)
if out_dir < 0:
    bmesh.ops.reverse_faces(bm, faces=bm.faces)
parts.append(kit.mesh(bm, "trunk", MAT))

# the foot and the crown, as the original's (its winding reversed to ours)
bm = bmesh.new()
layer = bm.loops.layers.uv.verify()
made = {}
for p in trunk:
    if p in band_set:
        continue
    vs = []
    for v in p.vertices:
        if v not in made:
            made[v] = bm.verts.new(src.vertices[v].co)
        vs.append(made[v])
    try:
        f = bm.faces.new(list(reversed(vs)))
    except ValueError:
        continue
    for loop, i in zip(f.loops, reversed(list(p.loop_indices))):
        loop[layer].uv = uvl[i].uv
parts.append(kit.mesh(bm, "foot", MAT))
kit.finish(parts, sharp=60)
