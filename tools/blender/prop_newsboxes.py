"""Build the row of three newspaper vending boxes (models/scenery/street/newspaper/newspaperall)
anew: each a steel cabinet with rounded edges, a raised upper door with its window set into
it, a lower door with its advertisement behind a recessed frame, a rounded coin box on top
and a rounded pull handle, standing where the original's do.

    Blender --background --python tools/blender/prop_newsboxes.py -- tools/props/newspaperall.json

Recipe: {"model": "models/scenery/street/newspaper/newspaperall.mdl", "method": "build", "texture": 1024,
         "picture": "newspaperall-seedvr2.png"}
"picture" is the earlier 2x upscale of the texture, kept next to the extracted model (it would
clash with the new texture in build/textures), baked from for sharper print.

The original is three plain boxes (the cabinets, open underneath), each with a box on top for
the coins, a small box at its front for the handle and two round knobs, all on one 512
texture, each box's front painted with its doors, window and advert. Each box is found as a
loose part and rebuilt in its own frame (its front edge, so each keeps its slight turn). The
doors, windows and adverts are placed where the texture paints them, measured from it in
the front's own units (DOORS, below). The original's picture is baked onto the new boxes'
own UVs (newspaperall-replace.png).
"""
import math
import os
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "newspaperall"
# per box, keyed by the side of the row it stands (by its world y): the upper door, its
# window, the lower door and its advert as (y0, y1, z0, z1) on the front, in world y and z,
# measured from the texture through the front's UVs
DOORS = {
    "left": dict(upper=(-39.4, -15.5, -3.8, 17.4), window=(-36.2, -18.7, -0.1, 13.9),
                 lower=(-39.4, -15.5, -26.3, -4.1), advert=(-37.8, -16.5, -21.6, -7.8)),
    "middle": dict(upper=(-11.7, 12.0, -6.2, 11.8), window=(-8.8, 9.1, -4.4, 9.2),
                   lower=(-11.7, 12.0, -22.7, -7.4), advert=(-10.4, 11.1, -22.5, -8.8)),
    "right": dict(upper=(14.2, 38.4, -11.0, 11.8), window=(18.0, 34.4, -7.9, 8.7),
                  lower=(14.6, 37.7, -27.5, -12.4), advert=(16.8, 35.6, -25.2, -13.3)),
}
PROUD, WINDOW, ADVERT = 0.28, 0.65, 0.3  # how far the doors stand out, the window and advert sit in

# the original's loose parts (points at the same place joined)
src = ctx.orig.data
bm = bmesh.new()
bm.from_mesh(src)
bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=0.01)
bm.verts.ensure_lookup_table()
parts, seen = [], set()
for v0 in bm.verts:
    if v0 in seen:
        continue
    group, todo = [], [v0]
    seen.add(v0)
    while todo:
        v = todo.pop()
        group.append(v.co.copy())
        for e in v.link_edges:
            w = e.other_vert(v)
            if w not in seen:
                seen.add(w)
                todo.append(w)
    parts.append(group)
bm.free()


def frame(points):
    """A box part's frame: its front edge's middle (top), the side axis along the front, the
    front's outward direction. The front is the side facing +x."""
    top = max(p.z for p in points)
    corners = sorted({(round(p.x, 2), round(p.y, 2)) for p in points if abs(p.z - top) < 0.05},
                     key=lambda c: -c[0])[:2]
    a, b = sorted(corners, key=lambda c: c[1])
    side = Vector((b[0] - a[0], b[1] - a[1], 0)).normalized()
    front = Vector((side.y, -side.x, 0))
    return Vector(((a[0] + b[0]) / 2, (a[1] + b[1]) / 2, 0)), side, front


def local_bounds(points, origin, side, front):
    s = [(p - origin).dot(side) for p in points]
    d = [(p - origin).dot(front) for p in points]
    z = [p.z for p in points]
    return min(d), max(d), min(s), max(s), min(z), max(z)


def rounded_box(d0, d1, s0, s1, z0, z1, radius, segments=3):
    bm = bmesh.new()
    vs = bmesh.ops.create_cube(bm, size=1)["verts"]
    for v in vs:
        v.co = Vector((d0 if v.co.x < 0 else d1, s0 if v.co.y < 0 else s1, z0 if v.co.z < 0 else z1))
    if radius > 0:
        bmesh.ops.bevel(bm, geom=list(bm.edges), offset=radius, segments=segments, profile=0.5,
                        affect="EDGES", clamp_overlap=True)
    return bm


def place(bm, origin, side, front, label):
    m = Matrix(((front.x, side.x, 0, origin.x), (front.y, side.y, 0, origin.y), (0, 0, 1, 0), (0, 0, 0, 1)))
    bm.transform(m)
    return kit.mesh(bm, label, MAT)


def boolean(ob, other, op):
    mod = ob.modifiers.new(op, "BOOLEAN")
    mod.operation, mod.object, mod.solver = op, other, "EXACT"
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=mod.name)
    bpy.data.objects.remove(other)


cabinets = [p for p in parts if len(p) >= 8 and min(q.z for q in p) < -20]
tops = [p for p in parts if len(p) >= 8 and min(q.z for q in p) > 12 and max(q.z for q in p) > 25]
handles = [p for p in parts if p not in cabinets and p not in tops and max(q.z for q in p) - min(q.z for q in p) > 5]
knobs = [p for p in parts if p not in cabinets and p not in tops and p not in handles]
new = []
for cab in sorted(cabinets, key=lambda p: sum(q.y for q in p)):
    cy = sum(q.y for q in cab) / len(cab)
    doors = DOORS["left" if cy < -15 else "right" if cy > 15 else "middle"]
    origin, side, front = frame(cab)
    d0, d1, s0, s1, z0, z1 = local_bounds(cab, origin, side, front)
    body = place(rounded_box(d0, d1, s0, s1, z0, z1, 0.7), origin, side, front, "cabinet")

    def rect(r):  # a front rectangle's ends, measured in world y, along the box's front
        return [(y - origin.y) / side.y for y in r[:2]]

    for key in ("upper", "lower"):
        a, b = sorted(rect(doors[key]))
        za, zb = doors[key][2:]
        boolean(body, place(rounded_box(d1 - 1.0, d1 + PROUD, a, b, za, zb, 0.18, 2), origin, side, front, "door"),
                "UNION")
    for key, depth in (("window", WINDOW), ("advert", ADVERT)):
        a, b = sorted(rect(doors[key]))
        za, zb = doors[key][2:]
        boolean(body, place(rounded_box(d1 + PROUD - depth, d1 + 2, a, b, za, zb, 0), origin, side, front, "cut"),
                "DIFFERENCE")
    new.append(body)
for top in tops:
    origin, side, front = frame(top)
    new.append(place(rounded_box(*local_bounds(top, origin, side, front), 0.55), origin, side, front, "coins"))
for h in handles:
    origin, side, front = frame(h)
    new.append(place(rounded_box(*local_bounds(h, origin, side, front), 0.3, 2), origin, side, front, "handle"))
for k in knobs:  # small discs: kept as their shape, rebuilt round
    c = sum(k, Vector()) / len(k)
    r = max((Vector((q.x, q.y, 0)) - Vector((c.x, c.y, 0))).length for q in k)
    hz = max(q.z for q in k) - min(q.z for q in k)
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, segments=12, radius1=r * 0.85, radius2=r * 0.85, depth=hz,
                          matrix=Matrix.Translation(c))
    new.append(kit.mesh(bm, "knob", MAT))

# one object, its picture baked from the original's
bpy.ops.object.select_all(action="DESELECT")
for ob in new:
    ob.select_set(True)
bpy.context.view_layer.objects.active = new[0]
bpy.ops.object.join()
out = bpy.context.active_object
picture = ctx.recipe.get("picture")
kit.bake(out, size=ctx.recipe.get("texture", 1024), reach=6.0, extrusion=1.2,
         picture=picture and os.path.join(kit.ROOT, "build", "props", os.path.dirname(ctx.rel), ctx.name, picture))
kit.finish([out], orient=True, sharp=40)
