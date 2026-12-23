"""Make the fire hydrant (models/scenery/street/hydrant/hydranta) round: its barrel and its six
nozzles and caps are eight- to twelve-sided; each gets three times the sides, every point
on a true circle, while the pentagon nuts and the flange bolts stay as they are.

    Blender --background --python tools/blender/prop_hydrant.py -- tools/props/hydranta.json

Recipe: {"model": "models/scenery/street/hydrant/hydranta.mdl", "method": "build", "cuts": 2}

Each loose part is turned about its own axis: the barrel about the vertical through its
flange's centre (x 0.37), each nozzle about the horizontal line from the barrel's axis
through the part's middle, at its height. A part is round when its points fall on rings
(the same distance along the axis) of seven points or more at about one distance from it;
the nuts (five directions a ring) and bolts (six) are not. The edges running round each ring are
split "cuts" times and every point is set on its ring's circle (the ring's mean distance,
rings at one height but different distances kept apart), so the UVs, interpolated along
the split edges, keep the game's texture where it was: no new texture.
"""
import math
import os
import sys
from collections import defaultdict

import bmesh
import bpy
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
CUTS = ctx.recipe.get("cuts", 2)
TOL_T, GAP_R = 0.03, 0.08  # one ring: along the axis within TOL_T; distances apart by GAP_R are two

me = ctx.orig.data.copy()
bm = bmesh.new()
bm.from_mesh(me)
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the game's winding, as Blender's
uvl = bm.loops.layers.uv.active

# loose parts by position (the UV seams split points that are one)
key = lambda v: tuple(round(c, 3) for c in v.co)  # noqa: E731
same = defaultdict(list)
for v in bm.verts:
    same[key(v)].append(v)
part_of, parts = {}, []
for v0 in bm.verts:
    if v0 in part_of:
        continue
    group, todo = [], [v0]
    part_of[v0] = len(parts)
    while todo:
        v = todo.pop()
        group.append(v)
        for w in [e.other_vert(v) for e in v.link_edges] + same[key(v)]:
            if w not in part_of:
                part_of[w] = len(parts)
                todo.append(w)
    parts.append(group)
body = max(parts, key=len)


def fit_centre(pts):
    """The centre of the circle through 2D points (least squares)."""
    n = len(pts)
    sx = sum(p[0] for p in pts) / n
    sy = sum(p[1] for p in pts) / n
    u = [(p[0] - sx, p[1] - sy) for p in pts]
    suu = sum(a * a for a, b in u)
    svv = sum(b * b for a, b in u)
    suv = sum(a * b for a, b in u)
    r1 = sum(a * (a * a + b * b) for a, b in u) / 2
    r2 = sum(b * (a * a + b * b) for a, b in u) / 2
    det = suu * svv - suv * suv
    if abs(det) < 1e-9:
        return sx, sy
    return sx + (r1 * svv - r2 * suv) / det, sy + (r2 * suu - r1 * suv) / det


def clusters(values, gap):
    values = sorted(values)
    out = [[values[0]]]
    for x in values[1:]:
        if x - out[-1][-1] > gap:
            out.append([])
        out[-1].append(x)
    return out


def angles(ring, origin, d):
    """The distinct directions (to 3 degrees) of a ring's points round its axis."""
    u = d.cross(Vector((0, 0, 1)))
    u = (u if u.length > 1e-6 else Vector((1, 0, 0))).normalized()
    w = u.cross(d)
    out = []
    for v in ring:
        q = v.co - origin
        a = math.degrees(math.atan2(q.dot(w), q.dot(u))) % 360
        if all(min(abs(a - b), 360 - abs(a - b)) > 3 for b in out):
            out.append(a)
    return out


def nozzle_axis(pts):
    """A nozzle's axis: of the directions near the one from the barrel's axis to its middle,
    the one along which its points fall into the fewest rings; through the rings' centres."""
    spots = list({tuple(round(c, 3) for c in p): p for p in pts}.values())
    c = sum(spots, Vector()) / len(spots)
    a0 = math.atan2(c.y - AXIS0.y, c.x - AXIS0.x)
    best = None
    for i in range(-60, 61):
        for j in range(-20, 21, 2):
            a, tilt = a0 + math.radians(i * 0.5), math.radians(j * 0.5)
            d = Vector((math.cos(a) * math.cos(tilt), math.sin(a) * math.cos(tilt), math.sin(tilt)))
            n = len(clusters([p.dot(d) for p in spots], TOL_T))
            if best is None or n < best[0]:
                best = (n, d)
    d = best[1]
    u = d.cross(Vector((0, 0, 1))).normalized()
    w = u.cross(d)
    centres = []
    for ring in clusters([p.dot(d) for p in spots], TOL_T):
        if len(ring) >= 6:
            members = [p for p in spots if ring[0] - 1e-6 <= p.dot(d) <= ring[-1] + 1e-6]
            centres.append(fit_centre([(p.dot(u), p.dot(w)) for p in members]))
    if not centres:  # no ring of seven points: a nut or a bolt
        return None
    su = sum(x for x, _ in centres) / len(centres)
    sw = sum(y for _, y in centres) / len(centres)
    return u * su + w * sw, d


# the barrel's axis: vertical, through the centre of its widest ring
bpts = [v.co for v in body]
zlow = min(p.z for p in bpts)
cx, cy = fit_centre([(p.x, p.y) for p in bpts if abs(p.z - zlow) < TOL_T])
AXIS0 = Vector((cx, cy, 0))
descs, ring_edges = [], set()  # each round part: its axis and rings; the edges round its rings
for group in parts:
    pts = [v.co for v in group]
    if group is body:
        origin, d = AXIS0.copy(), Vector((0, 0, 1))
    elif nozzle_axis(pts):
        origin, d = nozzle_axis(pts)
    else:
        continue

    def t_of(p, origin=origin, d=d):
        return (p - origin).dot(d)

    def rad(p, origin=origin, d=d):
        q = p - origin
        return (q - d * q.dot(d)).length

    # rings: points at one distance along the axis, split by distance from it
    by_t = []
    for v in sorted(group, key=lambda v: t_of(v.co)):
        if not by_t or t_of(v.co) - t_of(by_t[-1][-1].co) > TOL_T:
            by_t.append([])
        by_t[-1].append(v)
    rings = []
    for vs in by_t:
        vs = sorted(vs, key=lambda v: rad(v.co))
        cur = [vs[0]]
        for v in vs[1:]:
            if rad(v.co) - rad(cur[-1].co) > GAP_R:
                rings.append(cur)
                cur = []
            cur.append(v)
        rings.append(cur)
    found = []
    for ring in rings:
        if min(rad(v.co) for v in ring) > 0.2 and len(angles(ring, origin, d)) >= 7:
            found.append((sum(t_of(v.co) for v in ring) / len(ring), sum(rad(v.co) for v in ring) / len(ring), len({key(v) for v in ring})))
            members = set(ring)
            ring_edges |= {e for v in ring for e in v.link_edges
                           if e.other_vert(v) in members}
    if found:
        lo = Vector([min(p[i] for p in pts) - 0.1 for i in range(3)])
        hi = Vector([max(p[i] for p in pts) + 0.1 for i in range(3)])
        descs.append((origin, d, found, lo, hi))

# the triangles back into quads first, so the split edges join straight across each band
bmesh.ops.join_triangles(bm, faces=[f for f in bm.faces if len(f.verts) == 3], cmp_seam=False, cmp_sharp=False,
                         cmp_uvs=True, cmp_vcols=False, cmp_materials=True,
                         angle_face_threshold=math.radians(40), angle_shape_threshold=math.radians(60))
ring_edges = [e for e in ring_edges if e.is_valid]
bmesh.ops.subdivide_edges(bm, edges=ring_edges, cuts=CUTS, use_grid_fill=False)
# every point on a round part's ring (the original's, and the new ones on the split edges)
# set on that ring's circle; the inscribed ring of an n-sided one reaches cos(180/n) of it
moved = 0
for v in bm.verts:
    best = None
    for origin, d, found, lo, hi in descs:
        if not all(lo[i] <= v.co[i] <= hi[i] for i in range(3)):
            continue
        q = v.co - origin
        t = q.dot(d)
        radial = q - d * t
        rho = radial.length
        for rt, r, n in found:
            if abs(rt - t) < TOL_T * 2 and r * math.cos(math.pi / n) - 0.05 <= rho <= r + 0.05:
                err = abs(rt - t) + abs(r - rho)
                if best is None or err < best[0]:
                    best = (err, origin + d * t + radial.normalized() * r)
    if best:
        v.co = best[1]
        moved += 1
print(f"{len(descs)} round parts, {moved} points on circles")

bm.to_mesh(me)
bm.free()
me.materials.clear()
me.materials.append(kit.material(ctx.name))
ob = bpy.data.objects.new("hydrant", me)
bpy.context.collection.objects.link(ob)
bpy.context.view_layer.objects.active = ob
bpy.ops.mesh.customdata_custom_splitnormals_clear()  # the imported normals no longer fit
kit.finish([ob], sharp=40)
