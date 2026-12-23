"""Build the haven's laptop (models/scenery/misc/laptop/laptop2clean, Carson's computer) anew:
real keys standing in a recessed keyboard, the touchpad sunk into the palm rest with its round
button standing proud, the speaker grille's slots cut into the deck, the quick-launch strip
raised, the base's edges rounded on four rubber feet; the lid a rounded slab with the screen
set into its bezel and two hinge barrels where it meets the base.

    Blender --background --python tools/blender/prop_laptop.py -- tools/props/laptop2clean.json

Recipe: {"model": "models/scenery/misc/laptop/laptop2clean.mdl", "method": "build", "jointed": true}

The model has bones (the base, the lid, the lid's latch); the game ties each new point to the
bones of the original's nearest point (prop_remodel.c), so the new base and lid lie over the
old ones and the latch is kept as it is. The base is x -6.98 to 6.98, y -3.29 (the hinge) to
7.87 (the front), z 0 to 1.1; the lid leans back from the hinge with the screen on its inner
face. The keys are found in the deck's picture (the keycaps are lighter than the gaps between
them: rows by the share of key pixels across, then keys along each row) and set out through
the deck's mapping, so each key stands on its own picture. Every face takes the mapping of
the original's nearest face facing its way (prop_kit.plane_uvs); the keys and the deck's cut
walls take the deck's, turned to them, so they show the key's own edge.
"""
import math
import os
import sys

import bmesh
import bpy
import numpy as np
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT, SCREEN = "laptop2clean", "screen"
DECK = 1.1
WELL, CAP = 0.05, 0.055  # the keyboard's recess below the deck; the keys' tops above it

src = ctx.sources[MAT].data
uvl = src.uv_layers.active.data

# the deck's mapping, (x, y) to (u, v), fitted from its top faces; and back
rows = []
for p in src.polygons:
    if p.normal.z < -0.99 and all(DECK - 0.05 < src.vertices[v].co.z < DECK + 0.05 for v in p.vertices):  # wound clockwise
        for v, i in zip(p.vertices, p.loop_indices):
            co = src.vertices[v].co
            rows.append((co.x, co.y, 1.0, uvl[i].uv.x, uvl[i].uv.y))
A = np.array(rows)
to_uv, *_ = np.linalg.lstsq(A[:, :3], A[:, 3:], rcond=None)
M = to_uv[:2].T  # uv = M @ (x, y) + to_uv[2]
Minv = np.linalg.inv(M)


def deck_point(col, row):
    """The deck's point painted at the picture's pixel (column, row from the top)."""
    uv = np.array((col / W, 1 - row / H)) - to_uv[2]
    x, y = Minv @ uv
    return x, y


def deck_rect(c0, c1, r0, r1):
    pts = [deck_point(c, r) for c in (c0, c1) for r in (r0, r1)]
    xs, ys = [p[0] for p in pts], [p[1] for p in pts]
    return min(xs), max(xs), min(ys), max(ys)


# the keys: rows of the picture where most pixels are keycap, then the keys along each row
picture = bpy.data.images.load(os.path.join(kit.ROOT, "build", "props", ctx.rel, MAT + ".png"))
W, H = picture.size
PX = np.array(picture.pixels[:]).reshape(H, W, 4)[::-1, :, :3].mean(axis=2) * 255  # rows from the top


def bands(profile, share, least):
    out, start = [], None
    for i, v in enumerate(list(profile) + [0]):
        if v > share and start is None:
            start = i
        elif v <= share and start is not None:
            if i - start >= least:
                out.append((start, i))
            start = None
    return out


def find_keys(r0, r1, c0, c1, share=0.45):
    keyish = PX[r0:r1, c0:c1] > 36
    keys = []
    for a, b in bands(keyish.mean(axis=1), share, 8):
        for c, d in bands(keyish[a + 2:b - 2].mean(axis=0), 0.5, 7):
            keys.append((c0 + c, c0 + d, r0 + a, r0 + b))
    return keys


S = W / 512
keys = find_keys(int(46 * S), int(158 * S), int(20 * S), int(340 * S))
keys += find_keys(int(158 * S), int(172 * S), int(270 * S), int(340 * S), 0.3)  # the arrows' lower row
print(f"{len(keys)} keys")

parts = []


def block(lo, hi, ease, seg=2, label="block", mat=MAT):
    bm = bmesh.new()
    for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
        v.co = Vector([lo[i] if v.co[i] < 0 else hi[i] for i in range(3)])
    if ease:
        bmesh.ops.bevel(bm, geom=list(bm.edges), offset=ease, segments=seg, profile=0.5,
                        affect="EDGES", clamp_overlap=True)
    return kit.mesh(bm, label, mat)


def rounded_slot(x0, x1, y0, y1, z0, z1, r, seg=4, label="slot"):
    """A box with its corners seen from above rounded (radius r)."""
    bm = bmesh.new()
    pts = []
    for cx, cy, a0 in ((x0 + r, y0 + r, 180), (x1 - r, y0 + r, 270), (x1 - r, y1 - r, 0), (x0 + r, y1 - r, 90)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    f = bm.faces.new([bm.verts.new((x, y, z0)) for x, y in pts])
    ext = bmesh.ops.extrude_face_region(bm, geom=[f])
    for v in [g for g in ext["geom"] if isinstance(g, bmesh.types.BMVert)]:
        v.co.z = z1
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, MAT)


def cut(ob, cutter):
    mod = ob.modifiers.new("cut", "BOOLEAN")
    mod.operation, mod.object, mod.solver = "DIFFERENCE", cutter, "EXACT"
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=mod.name)
    bpy.data.objects.remove(cutter)


# the base, on its feet, with the keyboard's recess, the touchpad's and the grille's slots cut in
base = block((-6.98, -3.2, 0.12), (6.98, 7.87, DECK), 0.18, 2, "base")
kx0, kx1, ky0, ky1 = deck_rect(min(k[0] for k in keys), max(k[1] for k in keys),
                               min(k[2] for k in keys), max(k[3] for k in keys))
cut(base, block((kx0 - 0.04, ky0 - 0.04, DECK - WELL), (kx1 + 0.04, ky1 + 0.04, DECK + 1), 0.0))
tx0, tx1, ty0, ty1 = deck_rect(126 * S, 192 * S, 178 * S, 222 * S)
cut(base, rounded_slot(tx0, tx1, ty0, ty1, DECK - 0.03, DECK + 1, 0.35, 5))
for r in (32.5, 36.5, 40.5):  # the speaker grille's three slots
    gx0, gx1, gy0, gy1 = deck_rect(41 * S, 76 * S, (r - 0.8) * S, (r + 0.8) * S)
    cut(base, rounded_slot(gx0, gx1, gy0, gy1, DECK - 0.04, DECK + 1, min(gy1 - gy0, gx1 - gx0) / 2 - 0.002, 3))
parts.append(base)

# the keys: each a cap narrowing to its top, standing in the recess
for c0, c1, r0, r1 in keys:
    x0, x1, y0, y1 = deck_rect(c0, c1, r0, r1)
    bm = bmesh.new()
    lo = [bm.verts.new((x, y, DECK - WELL - 0.01)) for x, y in ((x0 + 0.01, y0 + 0.01), (x1 - 0.01, y0 + 0.01),
                                                             (x1 - 0.01, y1 - 0.01), (x0 + 0.01, y1 - 0.01))]
    hi = [bm.verts.new((x, y, DECK + CAP)) for x, y in ((x0 + 0.05, y0 + 0.05), (x1 - 0.05, y0 + 0.05),
                                                      (x1 - 0.05, y1 - 0.05), (x0 + 0.05, y1 - 0.05))]
    top = bm.faces.new(hi)
    for i in range(4):
        bm.faces.new((lo[i], lo[(i + 1) % 4], hi[(i + 1) % 4], hi[i]))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    top.normal_update()
    if top.normal.z < 0:
        bmesh.ops.reverse_faces(bm, faces=bm.faces)
    parts.append(kit.mesh(bm, "key", MAT))

# the touchpad's button, a low dome; the quick-launch strip, a raised pill
bx, by = deck_point(158 * S, 252 * S)
br = abs(deck_point(170 * S, 252 * S)[0] - bx)
bm = bmesh.new()
bmesh.ops.create_cone(bm, cap_ends=True, segments=24, radius1=br, radius2=br * 0.82, depth=0.1,
                      matrix=Matrix.Translation((bx, by, DECK)))
parts.append(kit.mesh(bm, "button", MAT))
qx0, qx1, qy0, qy1 = deck_rect(110 * S, 204 * S, 31 * S, 41 * S)
parts.append(rounded_slot(qx0, qx1, qy0, qy1, DECK - 0.02, DECK + 0.025, (qy1 - qy0) / 2 - 0.002, 5, "strip"))

# the rubber feet
for x in (-6.0, 6.0):
    for y in (-2.3, 6.9):
        bm = bmesh.new()
        bmesh.ops.create_cone(bm, cap_ends=True, segments=12, radius1=0.32, radius2=0.36, depth=0.14,
                              matrix=Matrix.Translation((x, y, 0.07)))
        parts.append(kit.mesh(bm, "foot", MAT))

# the lid, in its own frame: s across, t up from the hinge, w out of the screen. It is a
# wedge (thicker at the hinge), so its inner face, its back and the screen are each fitted
# as a plane w = a + b t from the original's faces
screen_tris = [p for p in ctx.sources[SCREEN].data.polygons]
n_out = -sum((p.normal for p in screen_tris), Vector()).normalized()  # the source is wound clockwise
if n_out.y < 0:
    n_out = -n_out
X = Vector((1, 0, 0))
U = X.cross(n_out).normalized()
frame = Matrix(((X.x, U.x, n_out.x, 0), (X.y, U.y, n_out.y, 0), (X.z, U.z, n_out.z, 0), (0, 0, 0, 1)))
latch_part = lambda co: abs(co.x) < 1.45 and co.z > 10.95  # noqa: E731
inner, back, lid_t = [], [], []
for p in src.polygons:
    co = [src.vertices[v].co for v in p.vertices]
    if any(latch_part(c) for c in co):
        continue
    n = -p.normal  # outward
    ts = [c.dot(U) for c in co]
    if min(ts) < 1.0:  # the base's faces
        continue
    if n.dot(n_out) > 0.8:
        inner.append((p, co))
        lid_t += ts
    elif n.dot(n_out) < -0.8:
        back.append((p, co))
        lid_t += ts


def plane_fit(points):
    A = np.array([(1.0, q.dot(U)) for q in points])
    (a, b), *_ = np.linalg.lstsq(A, np.array([q.dot(n_out) for q in points]), rcond=None)
    return lambda tt: a + b * tt


wi = plane_fit([c for p, co in inner if p.area > 1.0 for c in co])
wb = plane_fit([c for p, co in back if p.area > 5.0 for c in co])
scr = [v.co for v in ctx.sources[SCREEN].data.vertices]
ws = plane_fit(scr)
t0, t1 = min(lid_t), max(lid_t)
ss0, ss1 = min(p.x for p in scr), max(p.x for p in scr)
st0, st1 = min(p.dot(U) for p in scr), max(p.dot(U) for p in scr)
print(f"lid: t {t0:.2f} to {t1:.2f}; thick {wi(t0) - wb(t0):.2f} at the hinge, {wi(t1) - wb(t1):.2f} at the top; "
      f"screen {wi(st0) - ws(st0):.2f} in")
# the inner face's picture (the lid seen from the front, its bezel round a stand-in screen)
rows = [(1.0, c.x, c.dot(U), uvl[i].uv.x, uvl[i].uv.y) for p, co in inner if p.area > 1.0
        for c, i in zip(co, p.loop_indices)]
A = np.array(rows)
inner_uv, *_ = np.linalg.lstsq(A[:, :3], A[:, 3:], rcond=None)


def wedge(s0, s1, ta, tb, lo, hi, label, mat=MAT):
    """A block in the lid's frame between the planes lo(t) and hi(t), placed in the world."""
    bm = bmesh.new()
    for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
        tt = ta if v.co.y < 0 else tb
        v.co = Vector((s0 if v.co.x < 0 else s1, tt, lo(tt) if v.co.z < 0 else hi(tt)))
    return bm


bm = wedge(-6.98, 6.98, t0, t1, wb, wi, "lid")
foot = [e for e in bm.edges if all(abs(v.co.y - t0) < 1e-4 for v in e.verts) and abs(e.verts[0].co.x - e.verts[1].co.x) > 1]
bmesh.ops.bevel(bm, geom=foot, offset=(wi(t0) - wb(t0)) * 0.45, segments=4, profile=0.5, affect="EDGES", clamp_overlap=True)
rest = [e for e in bm.edges if all(v.co.y > t0 + 0.4 for v in e.verts) and len(e.link_faces) == 2
        and e.link_faces[0].normal.dot(e.link_faces[1].normal) < 0.5]
bmesh.ops.bevel(bm, geom=rest, offset=0.1, segments=2, profile=0.5, affect="EDGES", clamp_overlap=True)
bm.transform(frame)
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the frame (s, t, w) is mirror-handed
lid = kit.mesh(bm, "lid", MAT)
pocket = lambda tt: ws(tt) - 0.03  # noqa: E731
bm = wedge(ss0 - 0.04, ss1 + 0.04, st0 - 0.04, st1 + 0.04, pocket, lambda tt: wi(tt) + 1, "pocket")
bm.transform(frame)
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the frame (s, t, w) is mirror-handed
cut(lid, kit.mesh(bm, "pocket", MAT))
parts.append(lid)
bm = wedge(ss0 - 0.04, ss1 + 0.04, st0 - 0.04, st1 + 0.04, lambda tt: ws(tt) - 0.1, lambda tt: ws(tt) - 0.01, "screen")
bm.transform(frame)
bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the frame (s, t, w) is mirror-handed
parts.append(kit.mesh(bm, "screen", SCREEN))

# the hinge barrels, on the deck's back edge where the picture paints their covers
for c0, c1 in ((49, 90), (269, 307)):
    xa, xb = sorted((deck_point(c0 * S, 17 * S)[0], deck_point(c1 * S, 17 * S)[0]))
    hy = deck_point((c0 + c1) / 2 * S, 17 * S)[1]
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, segments=16, radius1=0.27, radius2=0.27, depth=xb - xa,
                          matrix=Matrix.Translation(((xa + xb) / 2, hy, DECK - 0.04))
                          @ Matrix.Rotation(math.radians(90), 4, "Y"))
    parts.append(kit.mesh(bm, "hinge", MAT))

# the latch, as the original's (its own bone)
bm = bmesh.new()
layer = bm.loops.layers.uv.verify()
made = {}
for p in src.polygons:
    co = [src.vertices[v].co for v in p.vertices]
    if not all(abs(c.x) < 1.45 and c.z > 11.0 for c in co):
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
latch = kit.mesh(bm, "latch", MAT)

# the mappings: the deck's for the keys, the hinges and the deck's cut walls, turned to them;
# the lid's front half (its inner face, the screen's pocket, its front edges) the inner
# face's own picture, set straight on
up = Vector((0, 0, 1))
deck_planes = kit.Planes(MAT)
for ob in parts:
    mat = ob.data.materials[0].name
    if mat == SCREEN:
        kit.plane_uvs(ob)
    elif ob.name.startswith(("key", "button", "strip", "hinge")):
        kit.plane_uvs(ob, planes=deck_planes, pick=lambda c, n: (c, up))
    elif ob.name.startswith("base"):
        kit.plane_uvs(ob, planes=deck_planes,
                      pick=lambda c, n: (c, up) if c.z > DECK - WELL - 0.02 and abs(c.x) < 6.7 and -2.9 < c.y < 7.6 else (c, n))
    elif ob.name.startswith("lid"):
        kit.plane_uvs(ob, planes=deck_planes)
        me = ob.data
        uv = me.uv_layers.active.data
        for p in me.polygons:
            c = p.center
            tt = c.dot(U)
            if c.dot(n_out) - wb(tt) > 0.5 * (wi(tt) - wb(tt)) and p.normal.dot(n_out) > -0.3:
                for i in p.loop_indices:
                    q = me.vertices[me.loops[i].vertex_index].co
                    uv[i].uv = tuple(np.array((1.0, q.x, q.dot(U))) @ inner_uv)
    else:
        kit.plane_uvs(ob, planes=deck_planes)
kit.finish(parts + [latch], sharp=40)
