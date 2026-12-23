"""Build the upholstered side chair (models/scenery/furniture/chairfancyhotel/chairfancyhotel,
four in the Santa Monica haven) anew as a real chair: tapered front legs; back posts that thin
and lean back as they rise; a seat frame of four rails between the legs; a seat cushion
crowned in the middle with a piping cord round its top edge; a shield-shaped back cushion
domed forward with piping round its face; and the serpentine crest rail across the top.

    Blender --background --python tools/blender/prop_hotelchair.py -- tools/props/chairfancyhotel.json

Recipe: {"model": "models/scenery/furniture/chairfancyhotel/chairfancyhotel.mdl", "method": "build"}

The chair faces +x. Its sizes are the original's, measured from slices of it: the back posts'
middles and thicknesses by height (POST), the crest rail's top (z 48.16 at its ends rising to
49.89 in the middle), the back cushion's outline (BACK), the seat (back edge y -3.11 to 15.4
at x -11.12, front edge y -4.84 to 17.15 at x 12.88, z 18.36 up to a crown of 20.5), the front
legs (1.16 by 1.4) and the seat frame (z 17.16 to 18.36). Both textures tile (a wood photo,
a blue fleur-de-lis fabric), so the new parts are mapped with their own projections at the
original's density: the wood's grain along each piece, the fabric boxed.
"""
import math
import os
import sys

import bmesh
from mathutils import Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
WOOD, FABRIC = "chairwood", "chairfabric"
YC = 6.13  # the chair's middle across
WOOD_ALONG, WOOD_ACROSS, CLOTH = 0.01, 0.25, 0.2  # texture repeats per unit

# the back posts by height: z, middle x, middle y offset from the post's foot outwards,
# thickness in x and in y
POST = [(-0.02, -11.9, 0.0, 1.16, 1.65), (22.0, -11.91, 0.0, 1.07, 1.61), (25.0, -11.94, 0.04, 0.95, 1.54),
        (30.0, -12.03, 0.03, 0.8, 1.43), (35.0, -12.23, 0.17, 0.68, 1.33), (40.0, -12.5, 0.55, 0.53, 1.25),
        (44.0, -12.84, 1.07, 0.48, 1.26), (46.0, -13.01, 1.34, 0.45, 1.25), (47.6, -13.12, 1.45, 0.44, 1.24)]
POST_Y = -3.415  # the left post's middle at its foot (the right one mirrored about YC)


def crest_top(y):
    """The crest's serpentine top: hollow near the ends, rising to a rounded peak."""
    d = min(abs(y - YC) / (YC + 4.35), 1.0)
    return 48.16 + (49.89 - 48.16) * (0.5 + 0.5 * math.cos(math.pi * d))


# the back cushion's outline in (y, z), its left half from the top down, mirrored
BACK = [(-4.35, 47.0), (-4.05, 45.0), (-3.44, 40.0), (-3.05, 35.0), (-2.85, 31.0), (-2.6, 28.6),
        (-2.0, 27.2), (0.0, 26.42), (2.0, 25.85), (4.0, 25.38), (YC, 25.12)]


def ring_faces(bm, rings, closed=True, cap0=None, cap1=None):
    m = len(rings[0])
    for a, b in zip(rings, rings[1:]):
        for j in range(m if closed else m - 1):
            bm.faces.new((a[j], a[(j + 1) % m], b[(j + 1) % m], b[j]))
    if cap0:
        bm.faces.new(list(reversed(rings[0])))
    if cap1:
        bm.faces.new(rings[-1])


def rounded_rect(w, h, r, seg):
    pts = []
    for ca, cb, a0 in ((w / 2 - r, h / 2 - r, 0), (-w / 2 + r, h / 2 - r, 90),
                       (-w / 2 + r, -h / 2 + r, 180), (w / 2 - r, -h / 2 + r, 270)):
        for k in range(seg + 1):
            a = math.radians(a0 + 90 * k / seg)
            pts.append((ca + r * math.cos(a), cb + r * math.sin(a)))
    return pts


def finish_part(bm, label, mat):
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


parts = []

# the back posts: horizontal sections up the measured middles
for side in (1, -1):
    bm = bmesh.new()
    rings = []
    for z, x, out, wx, wy in POST:
        y = POST_Y - out if side == 1 else 2 * YC - POST_Y + out
        rings.append([bm.verts.new((x + a, y + b, z)) for a, b in rounded_rect(wx, wy, min(0.14, wx / 3), 1)])
    ring_faces(bm, rings, cap0=True, cap1=True)
    parts.append(finish_part(bm, "post", WOOD))

# the front legs, tapering to the foot
for y in (-4.535, 16.78):
    bm = bmesh.new()
    rings = [[bm.verts.new((12.58 + a, y + b, z)) for a, b in rounded_rect(w, d, 0.12, 1)]
             for z, w, d in ((-0.02, 0.92, 1.1), (18.38, 1.16, 1.4))]
    ring_faces(bm, rings, cap0=True, cap1=True)
    parts.append(finish_part(bm, "leg", WOOD))


def beam(p0, p1, w, h, label, mat=WOOD, r=0.1):
    """A board from p0 to p1, w across (level) and h tall, its long edges eased."""
    axis = (p1 - p0).normalized()
    side = axis.cross(Vector((0, 0, 1))).normalized()
    up = side.cross(axis)
    bm = bmesh.new()
    rings = [[bm.verts.new(p + side * a + up * b) for a, b in rounded_rect(w, h, r, 1)] for p in (p0, p1)]
    ring_faces(bm, rings, cap0=True, cap1=True)
    return finish_part(bm, label, mat)


# the seat frame: four rails between the posts and the legs
RZ = (17.16 + 18.36) / 2
back_l, back_r = Vector((-11.9, POST_Y, RZ)), Vector((-11.9, 2 * YC - POST_Y, RZ))
front_l, front_r = Vector((12.58, -4.535, RZ)), Vector((12.58, 16.78, RZ))
axes = {}
for a, b in ((back_l, back_r), (front_l, front_r), (back_l, front_l), (back_r, front_r)):
    ob = beam(a, b, 0.7, 1.2, "rail")
    axes[ob.name] = (b - a).normalized()
    parts.append(ob)

# the seat cushion: a rounded trapezoid, its sides bellied, a piping cord round its top edge,
# its top crowned
def seat_outline(r=1.6, arc_seg=4, edge_seg=4):
    """The seat's corners rounded: the corners set in by r, each drawn round at r."""
    corners = [Vector((12.88, -4.84)), Vector((12.88, 17.15)), Vector((-11.12, 15.4)), Vector((-11.12, -3.11))]
    n = len(corners)
    edges = []  # each edge's line moved in by r: a point on it and its outward normal
    for i in range(n):
        a, b = corners[i], corners[(i + 1) % n]
        d = (b - a).normalized()
        out = Vector((d.y, -d.x))
        if out.dot(a - sum(corners, Vector((0, 0))) / n) < 0:
            out = -out
        edges.append((a - out * r, d, out))
    inner = []
    for i in range(n):
        (p0, d0, _), (p1, d1, _) = edges[i - 1], edges[i]
        s = ((p1 - p0).x * d1.y - (p1 - p0).y * d1.x) / (d0.x * d1.y - d0.y * d1.x)
        inner.append(p0 + d0 * s)
    pts = []
    for i in range(n):
        n0, n1 = edges[i - 1][2], edges[i][2]
        a0, a1 = math.atan2(n0.y, n0.x), math.atan2(n1.y, n1.x)
        while a1 - a0 > math.pi:
            a1 -= 2 * math.pi
        while a0 - a1 > math.pi:
            a1 += 2 * math.pi
        for k in range(arc_seg + 1):
            a = a0 + (a1 - a0) * k / arc_seg
            pts.append(inner[i] + Vector((math.cos(a), math.sin(a))) * r)
        q0, q1 = inner[i] + n1 * r, inner[(i + 1) % n] + n1 * r
        for k in range(1, edge_seg):
            pts.append(q0 + (q1 - q0) * k / edge_seg)
    return pts


outline = seat_outline()
centre = sum(outline, Vector((0, 0))) / len(outline)
normals = []
for i, p in enumerate(outline):
    t = (outline[(i + 1) % len(outline)] - outline[i - 1]).normalized()
    normals.append(Vector((t.y, -t.x)))
if sum((n.dot(p - centre) for n, p in zip(normals, outline))) < 0:
    normals = [-n for n in normals]
bm = bmesh.new()
rings = []
for off, z in ((-0.15, 18.3), (0.08, 18.75), (0.14, 19.2), (0.05, 19.6), (-0.25, 19.85)):
    rings.append([bm.verts.new((p.x + n.x * off, p.y + n.y * off, z)) for p, n in zip(outline, normals)])
for s, z in ((0.88, 20.15), (0.6, 20.38), (0.3, 20.48)):
    base = [Vector((p.x + n.x * -0.25, p.y + n.y * -0.25)) for p, n in zip(outline, normals)]
    rings.append([bm.verts.new((centre.x + (q.x - centre.x) * s, centre.y + (q.y - centre.y) * s, z)) for q in base])
ring_faces(bm, rings, cap0=True)
top = bm.verts.new((centre.x, centre.y, 20.52))
last = rings[-1]
for j in range(len(last)):
    bm.faces.new((last[j], last[(j + 1) % len(last)], top))
parts.append(finish_part(bm, "seat", FABRIC))


def cord(path, normal, radius, label, sides=6):
    """A piping cord along a closed path lying across normal."""
    bm = bmesh.new()
    n = len(path)
    rings = []
    for i in range(n):
        tng = (path[(i + 1) % n] - path[i - 1]).normalized()
        b = tng.cross(normal).normalized()
        rings.append([bm.verts.new(path[i] + radius * (math.cos(2 * math.pi * k / sides) * normal
                                                        + math.sin(2 * math.pi * k / sides) * b)) for k in range(sides)])
    ring_faces(bm, rings + [rings[0]], closed=True)
    return finish_part(bm, label, FABRIC)


parts.append(cord([Vector((p.x + n.x * 0.02, p.y + n.y * 0.02, 19.72)) for p, n in zip(outline, normals)],
                  Vector((0, 0, 1)), 0.13, "piping"))

# the back cushion: its outline on a back face leaning as the posts do, domed forward
left = BACK
right = [(2 * YC - y, z) for y, z in reversed(BACK[:-1])]
# top edge across under the crest rail, from the right top to the left top
topline = [(y, crest_top(y) - 1.2) for y in [16.55 - k * (16.55 + 4.35) / 12 for k in range(1, 12)]]
shield = left + right + topline  # anticlockwise seen from the front (+x)
sy = sum(y for y, _ in shield) / len(shield)
sz = sum(z for _, z in shield) / len(shield)


def back_x(z):
    return -12.92 - 0.2 * max(0.0, z - 30) / 18  # the back face, leaning back as it rises


bm = bmesh.new()
rings = []
for scale, lift in ((1.0, 0.0), (0.985, 0.9), (0.9, 1.7), (0.7, 2.25), (0.4, 2.48)):
    rings.append([bm.verts.new((back_x(z) + lift, sy + (y - sy) * scale, sz + (z - sz) * scale)) for y, z in shield])
ring_faces(bm, rings, cap0=True)
tip = bm.verts.new((back_x(sz) + 2.52, sy, sz))
for j in range(len(rings[-1])):
    bm.faces.new((rings[-1][j], rings[-1][(j + 1) % len(shield)], tip))
parts.append(finish_part(bm, "back", FABRIC))
parts.append(cord([Vector((back_x(z) + 0.75, sy + (y - sy) * 0.99, sz + (z - sz) * 0.99)) for y, z in shield],
                  Vector((1, 0, 0)), 0.12, "piping"))

# the crest rail: across the top, rising to the middle, its ends a little past the posts
bm = bmesh.new()
rings = []
ys = [-5.64 + (17.89 + 5.64) * k / 18 for k in range(19)]
for y, s in [(-5.8, 0.7)] + [(y, 1.0) for y in ys] + [(18.05, 0.7)]:  # the ends rounded off
    zc = crest_top(y) - 0.65
    rings.append([bm.verts.new((-12.98 + a * s, y, zc + b * s)) for a, b in rounded_rect(0.85, 1.3, 0.25, 2)])
ring_faces(bm, rings, cap0=True, cap1=True)
parts.append(finish_part(bm, "crest", WOOD))


# the mappings: the wood's grain along each piece, the fabric boxed
def wood_uvs(ob, along):
    """Grain along the piece, about the piece's middle, kept clear of the texture's carved
    strip near its top (v 0.8 up) and its dark right edge."""
    me = ob.data
    uv = me.uv_layers.active.data
    mid = sum((v.co for v in me.vertices), Vector()) / len(me.vertices)
    for p in me.polygons:
        n = p.normal
        across = along.cross(n)
        if across.length < 0.3:  # an end
            across = n.orthogonal()
        across.normalize()
        for i in p.loop_indices:
            q = me.vertices[me.loops[i].vertex_index].co - mid
            uv[i].uv = (0.45 + q.dot(across) * WOOD_ACROSS, 0.42 + q.dot(along) * WOOD_ALONG)


def cloth_uvs(ob):
    me = ob.data
    uv = me.uv_layers.active.data
    for p in me.polygons:
        k = max(range(3), key=lambda i: abs(p.normal[i]))
        a, b = [i for i in range(3) if i != k]
        for i in p.loop_indices:
            q = me.vertices[me.loops[i].vertex_index].co
            uv[i].uv = (q[a] * CLOTH, q[b] * CLOTH)


for ob in parts:
    if ob.data.materials[0].name == FABRIC:
        cloth_uvs(ob)
    elif ob.name.startswith("crest"):
        wood_uvs(ob, Vector((0, 1, 0)))
    elif ob.name in axes:
        wood_uvs(ob, axes[ob.name])
    else:
        wood_uvs(ob, Vector((0, 0, 1)))
kit.finish(parts, sharp=40)
