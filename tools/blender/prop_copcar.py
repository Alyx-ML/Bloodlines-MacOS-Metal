"""Rebuild the police car's wheels and roof light bar (models/scenery/vehicles/omnishpere/copcar);
the body, the glass and the interior stay the original's faces, their lighting as it was.

Each wheel: a round tyre with rounded shoulders, a bulging sidewall and four grooves cut round
its tread where the picture paints them; a rim lip; the hubcap's ring of thirty slots sunk as
real pockets between their bars, where the picture paints them; the hubcap domed with a groove
and a raised ring round its dark centre (the original is a sixteen-sided drum with a dished face).
The light bar: a chrome base rail, the lens modules as separate rounded blocks with dark gaps
between them, a rounded centre housing, the arrow stick behind with its three lenses standing
proud and two brackets holding it, and two mounting feet with pads and bolts (the original is
a few plain boxes).

    Blender --background --python tools/blender/prop_copcar.py -- tools/props/copcar.json

Recipe: {"model": "models/scenery/vehicles/omnishpere/copcar.mdl", "method": "build"}

Measured from the original: the wheels about y at x 56.2 and -65.05, z 14.5, r 15.5, the tyre
|y| 30.45 to 38.11. Their faces are mapped flat from the side, u = 0.7532 - s 0.00452 dx and
v = 0.3403 + 0.00473 dz (s the side, +1 or -1), the tread round them: u once round from 0.3255,
v 0.2667 to 0.3255 across |y| 30.45 to 36.78; its pattern is painted only from u 0.304 to 0.674,
so the new tread takes that span (the original leaves a dark wedge). The picture's tread grooves
at v 0.2822, 0.2930, 0.3042 and 0.3150; the hubcap's bars every 12 degrees from 8 in the
picture, its slots from r 7.35 to 8.55, its dark centre inside r 2.8. The light bar: the rail
and lenses x 9.7 to 21.3 at z 59.1, 11.3 to 19.8 at 64.6, y within 24.7; the centre housing
x 9.1 to 22 and 11.1 to 20 up to 65.7, y within 6.2; the feet y 20.2 to 21.8 from z 56.2;
the arrow stick x 21.8 to 23.5, z 58.2 to 61.9.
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
BODY, BAR = "copcar", "LightBar"
WHEELS = [(56.2, 1), (56.2, -1), (-65.05, 1), (-65.05, -1)]
CZ, SIDES = 14.5, 30
U0, U1 = 0.304, 0.674  # the tread's painted pattern round the wheel
GROOVES = [30.45 + (v - 0.2667) * 6.33 / 0.0588 for v in (0.2822, 0.2930, 0.3042, 0.3150)]
SLOT_OUT, SLOT_IN, SLOT_W, SLOT_DEPTH = 8.55, 7.35, 37.9, 0.55


def in_wheel(p):
    return abs(p.y) > 30.3 and min(math.hypot(p.x - cx, p.z - CZ) for cx in (56.2, -65.05)) < 16.2


def copy_original(mat, drop, label):
    """The original's faces of a material, as they are, but for those whose corners all pass drop(point)."""
    bm = bmesh.new()
    bm.from_mesh(ctx.sources[mat].data)
    bmesh.ops.delete(bm, geom=[f for f in bm.faces if all(drop(v.co) for v in f.verts)], context="FACES")
    bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the extracted model is wound clockwise
    ob = kit.mesh(bm, label, mat)
    with bpy.context.temp_override(object=ob, active_object=ob):
        bpy.ops.mesh.customdata_custom_splitnormals_clear()
    return ob


# --- the wheels ---------------------------------------------------------------------------
def wheel_profile():
    """(r, w) from the middle of the wheel's back round the tyre to the hubcap's middle, w the
    distance out from the car's middle; the slot ring between SLOT_OUT and SLOT_IN is left to
    slot_ring()."""
    prof = [(0.0, 31.6), (10.3, 31.0), (13.5, 30.35), (15.2, 30.75), (15.5, 31.35)]
    for c in GROOVES:
        prof += [(15.5, c - 0.15), (15.16, c), (15.5, c + 0.15)]
    prof += [(15.5, 36.2), (15.3, 36.75), (14.6, 37.55), (13.2, 38.05), (11.4, 38.12),
             (10.0, 37.92),  # the tyre meets the rim
             (9.6, 38.12), (9.25, 38.38), (8.92, 38.32), (8.75, 37.95),  # the rim's lip
             (8.75, SLOT_W), (SLOT_OUT, SLOT_W), (SLOT_IN, SLOT_W), (7.0, SLOT_W),
             (6.85, 38.15), (5.6, 38.55), (4.3, 38.64), (4.0, 38.52),  # the dome and its groove
             (3.6, 38.72), (2.9, 38.66), (2.65, 38.38),  # the ring round the centre
             (0.0, 38.42)]
    return prof


def side_uv(dx, dz, s, scale=1.0):
    return (0.7532 - s * 0.00452 * dx * scale, 0.3403 + 0.00473 * dz * scale)


def tread_v(w):
    return 0.2667 + (w - 30.45) * 0.0588 / 6.33


def add_face(bm, uvl, corners, normal):
    """A face from (vert, uv) corners, turned to face along normal."""
    vs = [c[0] for c in corners]
    n = (vs[1].co - vs[0].co).cross(vs[-1].co - vs[0].co)
    if len(vs) > 3:
        n = Vector()
        for k in range(len(vs)):  # Newell's normal, for any polygon
            a, b = vs[k].co, vs[(k + 1) % len(vs)].co
            n += Vector(((a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y)))
    if n.dot(normal) < 0:
        corners = corners[::-1]
    f = bm.faces.new([c[0] for c in corners])
    uvs = {c[0]: c[1] for c in corners}
    for loop in f.loops:
        loop[uvl].uv = uvs[loop.vert]
    return f


def wheel(cx, s):
    """One wheel about y at (cx, CZ), its outer face toward s y."""
    prof = wheel_profile()
    # the bars stand every 12 degrees from 8 in the picture; a column under each
    th0, step = (4.0, -12.0) if s > 0 else (-172.0, 12.0)
    cols = [math.radians(th0 + step * j) for j in range(SIDES)]
    bm = bmesh.new()
    uvl = bm.loops.layers.uv.verify()

    def at(r, w, th):
        return Vector((cx + r * math.cos(th), s * w, CZ + r * math.sin(th)))

    rings = []
    for r, w in prof:
        if r < 1e-6:
            rings.append([bm.verts.new(at(0, w, 0))] * SIDES)
        else:
            rings.append([bm.verts.new(at(r, w, th)) for th in cols])
    i_slots = prof.index((SLOT_OUT, SLOT_W))
    for i in range(len(prof) - 1):
        if i == i_slots:
            continue
        (r0, w0), (r1, w1) = prof[i], prof[i + 1]
        dr, dw = r1 - r0, w1 - w0
        ln = math.hypot(dr, dw)
        nr, nw = dw / ln, -dr / ln
        tread = min(r0, r1) >= 15.1
        back = i == 0
        for j in range(SIDES):
            k = (j + 1) % SIDES
            mid = 0.5 * (cols[j] + (cols[j] + math.radians(step)))
            normal = Vector((nr * math.cos(mid), s * nw, nr * math.sin(mid)))
            corners = []
            for ii, jj in ((i, j), (i, j + 1), (i + 1, j + 1), (i + 1, j)):
                v = rings[ii][jj % SIDES]
                if tread:
                    uv = (U0 + (U1 - U0) * jj / SIDES, tread_v(prof[ii][1]))
                else:  # the back takes the picture's dark middle
                    uv = side_uv(v.co.x - cx, v.co.z - CZ, s, 0.25 if back else 1.0)
                corners.append((v, uv))
            if corners[0][0] is corners[1][0]:
                corners = corners[1:]
            elif corners[2][0] is corners[3][0]:
                corners = corners[:3]
            add_face(bm, uvl, corners, normal)
    # the slot ring: a bar over each column, a pocket between each two
    out, inn = rings[i_slots], rings[i_slots + 1]
    up = Vector((0, s, 0))
    tb = 1.0 / 12

    def suv(v):
        return (v, side_uv(v.co.x - cx, v.co.z - CZ, s))

    edges = []  # per sector: the slot's corners on the outer and inner chords
    for j in range(SIDES):
        k = (j + 1) % SIDES
        o1 = bm.verts.new(out[j].co.lerp(out[k].co, tb))
        o2 = bm.verts.new(out[j].co.lerp(out[k].co, 1 - tb))
        i1 = bm.verts.new(inn[j].co.lerp(inn[k].co, tb))
        i2 = bm.verts.new(inn[j].co.lerp(inn[k].co, 1 - tb))
        edges.append((o1, o2, i2, i1))
        top = [o1, o2, i2, i1]
        bot = [bm.verts.new(v.co - up * SLOT_DEPTH) for v in top]
        centre = sum((v.co for v in top), Vector()) / 4
        for a in range(4):
            b = (a + 1) % 4
            wall_mid = (top[a].co + top[b].co) / 2
            inward = centre - wall_mid
            inward -= up * inward.dot(up)
            add_face(bm, uvl, [suv(top[a]), suv(top[b]), suv(bot[b]), suv(bot[a])], inward)
        add_face(bm, uvl, [suv(v) for v in bot], up)
    for j in range(SIDES):
        prev = edges[j - 1]
        o1, o2, i2, i1 = edges[j]
        add_face(bm, uvl, [suv(prev[1]), suv(out[j]), suv(o1), suv(i1), suv(inn[j]), suv(prev[2])], up)
    return kit.mesh(bm, "wheel", BODY)


# --- the light bar ------------------------------------------------------------------------
def rounded(poly, radii, seg=3):
    """A polygon in (x, z) with each corner rounded (radius 0 keeps it sharp)."""
    pts = []
    n = len(poly)
    for k in range(n):
        p, a, b = Vector(poly[k]), Vector(poly[k - 1]), Vector(poly[(k + 1) % n])
        r = radii[k]
        if r <= 0:
            pts.append(tuple(p))
            continue
        p1 = p + (a - p).normalized() * min(r, (a - p).length * 0.45)
        p2 = p + (b - p).normalized() * min(r, (b - p).length * 0.45)
        for t in range(seg + 1):
            t /= seg
            q = (1 - t) ** 2 * p1 + 2 * (1 - t) * t * p + t * t * p2
            pts.append(tuple(q))
    return pts


def trap(xb0, xb1, zb, xt0, xt1, zt, rb, rt, d=0.0, seg=3):
    """A trapezoid in (x, z), bottom (xb0..xb1 at zb), top (xt0..xt1 at zt), set in by d,
    its bottom corners rounded rb and its top rt; anticlockwise seen from +y."""
    poly = [(xb1 - d, zb + d), (xt1 - d, zt - d), (xt0 + d, zt - d), (xb0 + d, zb + d)]
    ease = lambda r: max(r - d, 0.03) if r > 0 else 0.0  # as many points whatever d is
    return rounded(poly, [ease(rb), ease(rt), ease(rt), ease(rb)], seg)


def loft_y(bm, sections):
    """A closed piece through outlines in (x, z) at rising y, each (y, points)."""
    rings = [[bm.verts.new((x, y, z)) for x, z in pts] for y, pts in sections]
    for a, b in zip(rings, rings[1:]):
        n = len(a)
        for k in range(n):
            m = (k + 1) % n
            bm.faces.new((a[k], a[m], b[m], b[k]))
    bm.faces.new(list(reversed(rings[0])))
    bm.faces.new(rings[-1])


def block(bm, y0, y1, outline, ease):
    """A piece from y0 to y1 through outline(d), its ends' edges eased by ease."""
    loft_y(bm, [(y0, outline(ease)), (y0 + ease, outline(0.0)), (y1 - ease, outline(0.0)), (y1, outline(ease))])


def own_planes(keep):
    """The original light bar's faces of one part only, every one usable however small."""
    planes = kit.Planes(BAR, only=lambda pts, uvs: all(keep(p) for p in pts))
    planes.tris = [(pts, uvs, n, True) for pts, uvs, n, _ in planes.tris]
    return planes


def part(bm, label, keep):
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.loops.layers.uv.verify()
    ob = kit.mesh(bm, label, BAR)
    kit.plane_uvs(ob, planes=own_planes(keep))
    return ob


def x_front(z):
    return 9.7 + (z - 59.1) * (11.3 - 9.7) / 5.5


def x_back(z):
    return 21.3 - (z - 59.1) * (21.3 - 19.8) / 5.5


ZR = 60.45  # the top of the chrome rail
YB = 24.7
MOD = 2 * YB / 8
shell = lambda p: abs(abs(p.y) - YB) < 0.05 and (abs(p.z - 59.1) < 0.05 or abs(p.z - 64.6) < 0.05) and p.x < 21.5

bm = bmesh.new()
block(bm, -YB, YB, lambda d: trap(9.7, 21.3, 59.1, x_front(ZR), x_back(ZR), ZR, 0.35, 0.0, d), 0.25)
# the dark core the lenses stand on, seen only between them
loft_y(bm, [(-YB + 0.3, trap(x_front(ZR) + 0.35, x_back(ZR) - 0.35, ZR - 0.05, 11.65, 19.45, 64.25, 0.0, 0.6)),
            (YB - 0.3, trap(x_front(ZR) + 0.35, x_back(ZR) - 0.35, ZR - 0.05, 11.65, 19.45, 64.25, 0.0, 0.6))])
lens = lambda d: trap(x_front(ZR) + 0.04, x_back(ZR) - 0.04, ZR, 11.3, 19.8, 64.6, 0.1, 1.0, d)
for k in (0, 1, 2, 5, 6, 7):  # the middle two sit under the centre housing
    y0, y1 = -YB + MOD * k + 0.14, -YB + MOD * (k + 1) - 0.14
    block(bm, y0 - (0.1 if k == 0 else 0), y1 + (0.1 if k == 7 else 0), lens, 0.12)
bar = part(bm, "lenses", shell)

bm = bmesh.new()
block(bm, -6.2, 6.2, lambda d: trap(9.1, 22.0, 59.1, 11.1, 20.0, 65.7, 0.3, 1.4, d), 0.3)
housing = part(bm, "housing", lambda p: abs(abs(p.y) - 6.2) < 0.05)

feet_keep = lambda p: 20.1 < abs(p.y) < 21.9 and p.z < 59.6
bm = bmesh.new()
for s in (-1, 1):
    ys = sorted((s * 19.9, s * 22.1))
    block(bm, ys[0], ys[1], lambda d: trap(11.4, 20.4, 56.2, 11.4, 20.4, 56.7, 0.2, 0.2, d, 2), 0.2)
    ys = sorted((s * 20.3, s * 21.7))
    block(bm, ys[0], ys[1], lambda d: trap(12.0, 19.8, 56.6, 13.1, 18.8, 59.5, 0.3, 0.0, d), 0.15)
    for x in (13.9, 18.0):  # the clamp bolts in the foot's outer face
        b = bmesh.new()
        kit.revolve(b, [(0.0, 0.0), (0.42, 0.0), (0.42, 0.22), (0.3, 0.3), (0.0, 0.32)], 6, a0=30)
        rot = Vector((0, 0, 1)).rotation_difference(Vector((0, s, 0))).to_matrix().to_4x4()
        b.transform(Matrix.Translation((x, s * 21.68, 57.9)) @ rot)
        bmesh.ops.recalc_face_normals(b, faces=b.faces)
        me = bpy.data.meshes.new("bolt")
        b.to_mesh(me)
        b.free()
        bm.from_mesh(me)
feet = part(bm, "feet", feet_keep)

bm = bmesh.new()
for yc in (-14.5, 14.5):  # the brackets holding the arrow stick to the bar
    block(bm, yc - 0.6, yc + 0.6, lambda d: rounded([(22.0 - d, 59.3 + d), (22.0 - d, 60.3 - d), (20.95 + d, 60.3 - d),
                                                       (20.95 + d, 59.3 + d)], [0.0, 0.15, 0.0, 0.0]), 0.08)
brackets = part(bm, "brackets", feet_keep)

stick_keep = lambda p: p.x > 21.7
bm = bmesh.new()
block(bm, -YB, YB, lambda d: rounded([(23.5 - d, 58.2 + d), (23.5 - d, 61.9 - d), (21.8 + d, 61.9 - d), (21.8 + d, 58.2 + d)],
                                     [max(0.45 - d, 0)] * 4), 0.15)
for u0, u1 in ((0.0, 0.156), (0.17, 0.83), (0.842, 1.0)):  # its red, amber and blue lenses
    y0, y1 = -YB + 2 * YB * u0 + 0.15, -YB + 2 * YB * u1 - 0.15
    block(bm, y0, y1, lambda d: rounded([(23.62 - d, 58.6 + d), (23.62 - d, 61.5 - d), (23.3, 61.5 - d), (23.3, 58.6 + d)],
                                        [max(0.12 - d, 0), max(0.12 - d, 0), 0.0, 0.0], 2), 0.06)
stick = part(bm, "arrow stick", stick_keep)

parts = [copy_original(BODY, in_wheel, "body"),
         copy_original("glass", lambda p: False, "glass"),
         copy_original("interior", lambda p: False, "interior")]
parts += [wheel(cx, s) for cx, s in WHEELS]
parts += [bar, housing, feet, brackets, stick]
kit.finish(parts, sharp=40)


# --- the kept faces' lighting as the original's -------------------------------------------
def restore_normals(src, dst, mats):
    """Every corner of the kept materials that is one of the original's (same place, same UV)
    takes the original's normal there; the rest keep their own."""
    def parse(path):
        v, vt, vn, faces, mat = [], [], [], [], None
        for line in open(path):
            p = line.split()
            if not p:
                continue
            if p[0] == "v":
                v.append(tuple(float(x) for x in p[1:4]))
            elif p[0] == "vt":
                vt.append(tuple(float(x) for x in p[1:3]))
            elif p[0] == "vn":
                vn.append(tuple(float(x) for x in p[1:4]))
            elif p[0] == "usemtl":
                mat = p[1]
            elif p[0] == "f":
                faces.append((mat, [tuple(int(i) - 1 for i in c.split("/")) for c in p[1:]]))
        return v, vt, vn, faces

    key = lambda m, p, t: (m, tuple(round(x, 3) for x in p), tuple(round(x, 4) for x in t))
    ov, ovt, ovn, ofaces = parse(src)
    known = {}
    for m, f in ofaces:
        if m not in mats or (m == BODY and all(in_wheel(Vector(ov[c[0]])) for c in f)):
            continue
        for c in f:
            known.setdefault(key(m, ov[c[0]], ovt[c[1]]), []).append(ovn[c[2]])
    v, vt, vn, _ = parse(dst)
    lines, out, mat, extra, ids, hits = open(dst).read().split("\n"), [], None, [], {}, 0
    for line in lines:
        p = line.split()
        if p and p[0] == "usemtl":
            mat = p[1]
        if p and p[0] == "f" and mat in mats:
            cs = []
            for c in p[1:]:
                vi, ti, ni = (int(i) - 1 for i in c.split("/"))
                cands = known.get(key(mat, v[vi], vt[ti]))
                if cands:
                    n = max(cands, key=lambda q: sum(a * b for a, b in zip(q, vn[ni])))
                    if n not in ids:
                        ids[n] = len(vn) + len(extra)
                        extra.append(n)
                    ni = ids[n]
                    hits += 1
                cs.append(f"{vi + 1}/{ti + 1}/{ni + 1}")
            line = "f " + " ".join(cs)
        out.append(line)
    last_vn = max(i for i, line in enumerate(out) if line.startswith("vn "))
    out[last_vn + 1:last_vn + 1] = ["vn %.4f %.4f %.4f" % n for n in extra]
    open(dst, "w").write("\n".join(out))
    print(f"restored the original's normals at {hits} corners")


restore_normals(os.path.join(kit.ROOT, "build", "props", ctx.rel, ctx.name + ".obj"), ctx.dst, {BODY, "glass", "interior"})
