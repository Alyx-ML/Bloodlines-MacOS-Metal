"""Build the haven's sofa (models/scenery/furniture/couchfancyhotel/couchfancyhotel) anew as the
period piece it pictures: the sabre-legged side frames cut from plank with their edges eased
and a turned boss on each scroll, the arched crest rail moulded round, the front legs as
tapering square posts standing in brass sabots with a ring under the die, a rosette on every
die (the original paints them on flat blocks), the rails as eased boards with a bead under the
front one, the bolsters round with gathered, pleated ends, piping and a button at the middle
of each end, the seat crowned with a rolled front edge and piping along it, and the back
upholstered with its edges tucked into the frame and piping along them.

    Blender --background --python tools/blender/prop_couch.py -- tools/props/couchfancyhotel.json

Recipe: {"model": "models/scenery/furniture/couchfancyhotel/couchfancyhotel.mdl", "method": "build"}

Measured from the original (it faces -x, its middle at y 0.72): side frames 1.66 thick
(y -36.98 to -35.32 and mirrored), their outline below; the crest's section the frames' top,
its top rising 1.24 in the middle; front legs 2.3 square from the floor to z 10.25 under dies
3.15 square to z 13.66, the corner ones splayed out a little at the foot; the front rail
x -12.06 to -10.84, z 10.97 to 13.3; bolsters radius 4.85 about y -36.09 / 37.52, z 23.54,
x -14.14 to 10.26; the seat's front at x -11.25 rising to 22.39 at its crown and rolling down
at the ends under the bolsters. The fabric is mapped by plane projections as the original's
are (fitted from its faces); the wood takes the original's mapping face by face
(prop_kit.plane_uvs). The back's rear and the arms' outer panels are the original's faces.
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
WOOD, CLOTH = "couch2", "fabric2"
YC = 0.72  # the sofa's middle across
MIRROR = Matrix.Translation((0, 2 * YC, 0)) @ Matrix.Diagonal((1, -1, 1, 1))


def mirrored(ob, label):
    """The part's copy on the other side."""
    bm = bmesh.new()
    bm.from_mesh(ob.data)
    bmesh.ops.transform(bm, matrix=MIRROR, verts=bm.verts)
    bmesh.ops.reverse_faces(bm, faces=bm.faces)
    return kit.mesh(bm, label, ob.data.materials[0].name)


def both(ob, label):
    return [ob, mirrored(ob, label)]


def block(lo, hi, bevel, label, mat=WOOD):
    bm = bmesh.new()
    for v in bmesh.ops.create_cube(bm, size=1)["verts"]:
        v.co = Vector(tuple(lo[i] if v.co[i] < 0 else hi[i] for i in range(3)))
    bmesh.ops.bevel(bm, geom=list(bm.edges), offset=bevel, segments=1, profile=0.5, affect="EDGES",
                    clamp_overlap=True)
    return kit.mesh(bm, label, mat)


def loft(rings, label, mat=WOOD, caps=True):
    """Closed sections joined in order."""
    bm = bmesh.new()
    vs = [[bm.verts.new(p) for p in ring] for ring in rings]
    m = len(rings[0])
    for r0, r1 in zip(vs, vs[1:]):
        for j in range(m):
            bm.faces.new((r0[j], r0[(j + 1) % m], r1[(j + 1) % m], r1[j]))
    if caps:
        bm.faces.new(vs[0])
        bm.faces.new(list(reversed(vs[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    if not caps:  # an open tube: turned out by its middle
        c = sum((v.co for v in bm.verts), Vector()) / len(bm.verts)
        if sum((f.calc_center_median() - c).dot(f.normal) for f in bm.faces) < 0:
            bmesh.ops.reverse_faces(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


def sheet(rows, label, mat, facing):
    bm = bmesh.new()
    vs = [[bm.verts.new(p) for p in row] for row in rows]
    for r0, r1 in zip(vs, vs[1:]):
        for j in range(len(r0) - 1):
            bm.faces.new((r0[j], r0[j + 1], r1[j + 1], r1[j]))
    bm.normal_update()
    if sum(f.normal.dot(facing(f.calc_center_median())) for f in bm.faces) < 0:
        bmesh.ops.reverse_faces(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


def cord(path, radius, label, mat, sides=6):
    """A round cord along a path, its frame carried along it without twisting."""
    bm = bmesh.new()
    t = (path[1] - path[0]).normalized()
    n = t.cross(Vector((0, 0, 1)) if abs(t.z) < 0.9 else Vector((1, 0, 0))).normalized()
    rings = []
    for i, p in enumerate(path):
        t = (path[min(i + 1, len(path) - 1)] - path[max(i - 1, 0)]).normalized()
        n = (n - t * n.dot(t)).normalized()
        b = t.cross(n)
        rings.append([bm.verts.new(p + radius * (math.cos(a) * n + math.sin(a) * b))
                      for a in (2 * math.pi * k / sides for k in range(sides))])
    for r0, r1 in zip(rings, rings[1:]):
        for j in range(sides):
            bm.faces.new((r0[j], r0[(j + 1) % sides], r1[(j + 1) % sides], r1[j]))
    bm.faces.new(rings[0])
    bm.faces.new(list(reversed(rings[-1])))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return kit.mesh(bm, label, mat)


def boss(centre, normal, radius, height, label, petals=0.0, sides=8):
    """A turned boss or rosette standing on a face: a low dome on a rim, the rim's ring pinched
    in and out by petals."""
    bm = bmesh.new()
    prof = [(radius, -0.03), (radius * 0.88, height * 0.45), (radius * 0.55, height * 0.55),
            (radius * 0.4, height * 0.85), (0.0, height)]
    kit.revolve(bm, prof, sides)
    if petals:
        for v in bm.verts:
            r = math.hypot(v.co.x, v.co.y)
            if abs(r - radius * 0.88) < 1e-4:
                k = round(math.degrees(math.atan2(v.co.y, v.co.x)) / (360 / sides)) % sides
                s = 1 + (petals if k % 2 else -petals)
                v.co.x, v.co.y = v.co.x * s, v.co.y * s
    rot = Vector((0, 0, 1)).rotation_difference(normal).to_matrix().to_4x4()
    bmesh.ops.transform(bm, matrix=Matrix.Translation(centre) @ rot, verts=bm.verts)
    return kit.mesh(bm, label, WOOD)


def copy_original(mat, keep, label):
    """The original's faces of a material whose middles pass keep(centre, normal), as they are."""
    bm = bmesh.new()
    bm.from_mesh(ctx.sources[mat].data)
    bm.normal_update()
    bmesh.ops.delete(bm, geom=[f for f in bm.faces if not keep(f.calc_center_median(), f.normal)],
                     context="FACES")
    bmesh.ops.reverse_faces(bm, faces=bm.faces)  # the extracted model is wound clockwise
    ob = kit.mesh(bm, label, mat)
    with bpy.context.temp_override(object=ob, active_object=ob):  # the import's normals, now reversed
        bpy.ops.mesh.customdata_custom_splitnormals_clear()
    return ob


def catmull(points, n):
    """n points evenly along a Catmull-Rom curve through 2D points."""
    pts = [points[0]] + list(points) + [points[-1]]
    dense = []
    for i in range(1, len(pts) - 2):
        p0, p1, p2, p3 = (Vector(p) for p in pts[i - 1:i + 3])
        for k in range(20):
            s = k / 20
            dense.append(0.5 * (2 * p1 + (p2 - p0) * s + (2 * p0 - 5 * p1 + 4 * p2 - p3) * s * s
                                + (3 * p1 - p0 - 3 * p2 + p3) * s ** 3))
    dense.append(Vector(points[-1]))
    acc = [0.0]
    for a, b in zip(dense, dense[1:]):
        acc.append(acc[-1] + (b - a).length)
    out = []
    for k in range(n):
        target = acc[-1] * k / (n - 1)
        i = next(i for i in range(1, len(acc)) if acc[i] >= target - 1e-9)
        s = (target - acc[i - 1]) / max(acc[i] - acc[i - 1], 1e-9)
        out.append(dense[i - 1].lerp(dense[i], s))
    return out


def chaikin_closed(points):
    out = []
    for p, q in zip(points, points[1:] + points[:1]):
        out += [tuple(0.75 * a + 0.25 * b for a, b in zip(p, q)), tuple(0.25 * a + 0.75 * b for a, b in zip(p, q))]
    return out


def interp(table, x):
    """Piecewise linear through (x, value) pairs, held at the ends."""
    if x <= table[0][0]:
        return table[0][1]
    for (x0, v0), (x1, v1) in zip(table, table[1:]):
        if x <= x1:
            return v0 + (v1 - v0) * (x - x0) / (x1 - x0)
    return table[-1][1]


wood, cloth = [], []

# --- the side frames: the original's outline, its curves eased, cut from 1.66 plank ----------
back_edge = kit.chaikin([(16.89, 0.15), (15.29, 2.65), (13.79, 5.78), (13.35, 9.29), (13.52, 13.52),
                         (14.06, 20.35), (14.73, 27.87), (15.5, 32.75), (16.84, 37.36), (18.81, 42.69)], 1)
scroll = kit.chaikin([(18.81, 42.69), (19.17, 43.42), (20.38, 43.47), (20.94, 44.0), (20.85, 44.91),
                      (19.97, 45.36), (18.82, 44.98), (17.52, 42.69)], 1)
front_up = kit.chaikin([(17.52, 42.69), (15.2, 37.63), (13.72, 33.8), (12.2, 30.16), (10.32, 27.67)], 1)
beak = kit.chaikin([(10.32, 27.67), (8.86, 26.79), (9.35, 25.27), (10.8, 26.15)], 1)
front_low = kit.chaikin([(10.8, 26.15), (10.95, 11.27), (11.08, 7.86), (12.13, 4.12), (14.71, 0.15)], 1)
outline = back_edge + scroll[1:] + front_up[1:] + beak[1:] + front_low[1:]
FRAME_OUT, FRAME_IN = -36.98, -35.32
bm = bmesh.new()
cap = bm.faces.new([bm.verts.new((x, FRAME_OUT, z)) for x, z in outline])
ext = bmesh.ops.extrude_face_region(bm, geom=[cap])
for v in ext["geom"]:
    if isinstance(v, bmesh.types.BMVert):
        v.co.y = FRAME_IN
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
rim = [e for e in bm.edges if abs(e.verts[0].co.y - e.verts[1].co.y) < 1e-6]
bmesh.ops.bevel(bm, geom=rim, offset=0.25, segments=1, profile=0.5, affect="EDGES", clamp_overlap=True)
wood += both(kit.mesh(bm, "side_frame", WOOD), "side_frame")
# a turned boss on the outside of each scroll
wood += both(boss(Vector((19.95, FRAME_OUT, 44.3)), Vector((0, -1, 0)), 0.78, 0.32, "scroll_boss"), "scroll_boss")

# --- the crest rail: the frames' top section swept across, its top arched ---------------------
CREST = [(17.53, 42.69), (18.81, 42.69), (19.17, 43.42), (20.38, 43.47), (20.94, 44.0), (20.85, 44.91),
         (19.97, 45.36), (18.82, 44.98)]
LIFT = [0, 0, 0, 0, 0, 0, 1.0, 0.88]
rings = []
for k in range(13):
    y = FRAME_IN - 0.1 + (2 * YC - 2 * FRAME_IN + 0.2) * k / 12
    arch = 1.24 * math.cos(math.pi / 2 * min(abs(y - YC) / 36.15, 1.0))
    sec = chaikin_closed([(x, z + arch * l) for (x, z), l in zip(CREST, LIFT)])
    rings.append([Vector((x, y, z)) for x, z in sec])
wood.append(loft(rings, "crest"))

# --- the front legs: brass sabots, tapering posts, a ring under each die, rosettes ------------
def section(cx, cy, z, hx, hy, ch):
    """A square post's section with its corners chamfered by ch."""
    return [Vector((cx + a, cy + b, z)) for a, b in
            ((hx, -hy + ch), (hx, hy - ch), (hx - ch, hy), (-hx + ch, hy), (-hx, hy - ch), (-hx, -hy + ch),
             (-hx + ch, -hy), (hx - ch, -hy))]


LEG_X = -10.76
CORNER_Y = [(0.04, -36.48), (0.82, -36.38), (4.08, -35.98), (6.73, -35.75), (10.25, -35.71)]
for name, yc in (("leg_corner", lambda z: interp(CORNER_Y, z)), ("leg_middle", lambda z: -12.345)):
    hx = lambda z: 1.12 + 0.06 * z / 10.25  # noqa: E731
    hy = lambda z: 1.05 + 0.12 * z / 10.25  # noqa: E731
    sab = loft([section(LEG_X, yc(z), z, hx(z) + a, hy(z) + a, 0.3 + a * 0.5)
                for z, a in ((0.04, 0.16), (1.74, 0.13), (1.82, 0.25), (2.14, 0.25), (2.22, 0.08))], name + "_sabot")
    post = loft([section(LEG_X, yc(z), z, hx(z) + a, hy(z) + a, 0.22 + a * 0.5)
                 for z, a in ((2.15, 0.0), (9.78, 0.0), (9.84, 0.13), (10.2, 0.13), (10.3, 0.02))], name, caps=False)
    y0 = yc(10.25)
    die = block((-12.31, y0 - 1.575, 10.3), (-9.16, y0 + 1.575, 13.66), 0.2, name + "_die")
    rosettes = [boss(Vector((-12.31, y0, 12.19)), Vector((-1, 0, 0)), 0.95, 0.3, "rosette", petals=0.1)]
    if name == "leg_corner":
        rosettes.append(boss(Vector((LEG_X - 0.975, y0 - 1.575, 12.19)), Vector((0, -1, 0)), 0.95, 0.3, "rosette",
                             petals=0.1))
    for ob in [sab, post, die] + rosettes:
        wood += both(ob, ob.name)

# --- the rails and the arms' posts ------------------------------------------------------------
# the long rails in halves, as the original maps each half on its own
wood += both(block((-12.06, -36.96, 10.97), (-10.84, YC, 13.3), 0.15, "front_rail"), "front_rail")
wood += both(cord([Vector((-12.02, -36.9, 11.12)), Vector((-12.02, YC, 11.12))], 0.17, "rail_bead", WOOD), "rail_bead")
wood += both(block((12.09, -36.79, 10.97), (13.44, YC, 13.98), 0.15, "back_rail"), "back_rail")
wood += both(block((-9.27, -36.96, 10.97), (11.39, -35.51, 13.41), 0.15, "side_rail"), "side_rail")
wood += both(block((-12.03, -36.99, 13.37), (-9.16, -34.43, 19.36), 0.15, "arm_post"), "arm_post")
# the back's rear, the original's
wood.append(copy_original(WOOD, lambda c, n: 13.0 < c.x < 18.6 and 14.0 < c.z < 42.8 and abs(c.y - YC) < 35.5,
                          "back_rear"))

# --- the bolsters: round, the ends gathered in pleats to a button, piping round each end -----
BOLSTER = [(0.0, -14.3), (0.55, -14.18), (0.7, -14.02), (2.4, -13.95), (3.9, -13.7), (4.75, -13.3),
           (5.0, -13.0), (4.85, -12.7), (4.85, 8.82), (5.0, 9.12), (4.75, 9.42), (3.9, 9.82), (2.4, 10.07),
           (0.7, 10.14), (0.55, 10.3), (0.0, 10.42)]
SIDES = 12
bolsters = []
for cy in (-36.09, 2 * YC + 36.09):
    bm = bmesh.new()
    kit.revolve(bm, BOLSTER, SIDES)
    for v in bm.verts:  # the gathers: every other fold stands out
        r = math.hypot(v.co.x, v.co.y)
        if any(abs(r - g) < 1e-4 for g in (2.4, 3.9)):
            k = round(math.degrees(math.atan2(v.co.y, v.co.x)) / (360 / SIDES)) % SIDES
            s = 1.07 if k % 2 else 0.93
            v.co.x, v.co.y = v.co.x * s, v.co.y * s
    # the revolve's axis (z) laid along x: (a, b, c) -> (c, a, b), a turn, not a mirror
    turn = Matrix(((0, 0, 1, 0), (1, 0, 0, cy), (0, 1, 0, 23.54), (0, 0, 0, 1)))
    bmesh.ops.transform(bm, matrix=turn, verts=bm.verts)
    ob = kit.mesh(bm, "bolster", CLOTH)
    ob["cy"] = cy
    bolsters.append(ob)

# --- the seat: crowned, the front rolled over to an edge with piping, rolling down at the ends --
# columns from the front's foot over the edge to the back: (x, z, crown, end roll, pull back)
COLS = [(-11.25, 13.13, 0.0, 0.0, 0.0), (-11.62, 15.8, 0.25, 0.15, 0.2), (-11.74, 18.2, 0.5, 0.35, 0.45),
        (-11.55, 20.0, 0.6, 0.6, 0.45), (-11.0, 20.95, 0.65, 0.8, 0.35), (-10.0, 21.55, 1, 1, 0),
        (-7.8, 22.02, 1, 1, 0), (-3.0, 22.3, 1, 1, 0), (1.97, 22.39, 1, 1, 0), (8.0, 22.3, 1, 1, 0),
        (13.68, 22.07, 1, 1, 0)]
EDGE = 4  # the front edge's column


def seat_point(col, d, y):
    x, z, crown, roll, pull = COLS[col]
    s = d - (36.2 - 2.4)
    drop = 2.4 - math.sqrt(max(2.4 ** 2 - s * s, 0.0)) if s > 0 else 0.0
    return Vector((x + pull * drop / 2.4, y, z - 0.77 * crown * (d / 27.88) ** 2 - roll * drop))


DS = [36.2, 35.8, 35.0, 33.8, 31.0, 27.0, 22.0, 16.0, 10.0, 5.0]
YS = [YC - d for d in DS] + [YC] + [YC + d for d in reversed(DS)]
seat = sheet([[seat_point(c, abs(y - YC), y) for c in range(len(COLS))] for y in YS], "seat", CLOTH,
             lambda c: Vector((-0.6, 0, 0.8)))
piping = [cord([seat_point(EDGE, abs(y - YC), y) + Vector((-0.12, 0, 0.12)) for y in YS], 0.2, "seat_piping", CLOTH)]

# --- the back: upholstered, rolled back into the frames at the sides, piping round it ---------
BACK = catmull([(12.16, 21.09), (11.77, 23.12), (12.65, 32.8), (14.89, 39.08), (17.14, 42.24), (17.53, 42.69)], 11)
R_TUCK = 1.6
FACE_R = 2 * YC - FRAME_IN  # the right frame's inside


def tuck(y):
    e = min(y - FRAME_IN, FACE_R - y)
    return R_TUCK - math.sqrt(R_TUCK ** 2 - (R_TUCK - e) ** 2) if e < R_TUCK else 0.0


ends = [0.0, 0.35, 0.9, 1.6]
YB = ([FRAME_IN + e for e in ends] + [FRAME_IN + 1.6 + (FACE_R - FRAME_IN - 3.2) * k / 10 for k in range(1, 10)]
      + [FACE_R - e for e in reversed(ends)])
back = sheet([[Vector((p.x + tuck(y), y, p.y)) for p in BACK] for y in YB], "back", CLOTH,
             lambda c: Vector((-1, 0, 0.2)))
piping.append(cord([Vector((17.33, FRAME_IN, 42.47)), Vector((17.33, FACE_R, 42.47))], 0.22, "back_piping", CLOTH))
for y in (FRAME_IN + 0.22, FACE_R - 0.22):
    piping.append(cord([Vector((p.x + 0.7, y, p.y)) for p in BACK[1:]], 0.2, "back_piping", CLOTH))
# the arms' outer panels under the bolsters, the original's
panels = copy_original(CLOTH, lambda c, n: abs(n.y) > 0.95 and 36.9 < abs(c.y - YC) < 37.6 and c.z < 30,
                       "arm_panels")

# --- mapping ----------------------------------------------------------------------------------
planes = kit.Planes(WOOD)
for ob in wood:
    if ob.name.startswith("back_rear"):
        continue
    kit.plane_uvs(ob, planes=planes)


def project(ob, fn):
    me = ob.data
    uv = me.uv_layers.active.data
    for p in me.polygons:
        for i in p.loop_indices:
            uv[i].uv = fn(me.vertices[me.loops[i].vertex_index].co, p)


def seat_uv(q, p):
    if p.normal.x < -0.6:  # the front, as the original's front is mapped
        return (-0.0028 * q.x - 0.0377 * q.y + 0.0005 * q.z + 0.072, 0.0134 * q.x + 0.0428 * q.z - 1.5704)
    return (-0.0374 * q.y + 0.0089 * q.z - 0.0771, 0.0443 * q.x - 0.0054 * q.z + 0.6346)


def back_uv(q, p):
    return (0.0344 * q.y + 1.0639, 0.0641 * q.z - 1.536)


project(seat, seat_uv)
project(piping[0], seat_uv)
project(back, back_uv)
for ob in piping[1:]:
    project(ob, back_uv)

AROUND = 3.0 / (2 * math.pi * 4.85)  # three repeats round a bolster
for ob in bolsters:
    cy = ob["cy"]
    left = cy < YC
    me = ob.data
    uv = me.uv_layers.active.data
    for p in me.polygons:
        if abs(p.normal.x) > 0.5:  # the gathered ends, projected flat as the original's are
            for i in p.loop_indices:
                q = me.vertices[me.loops[i].vertex_index].co
                uv[i].uv = ((0.0642 * q.y + 0.0122 * q.z + 2.0967, -0.0122 * q.y + 0.0642 * q.z - 1.9187) if left else
                            (-0.0642 * q.y + 0.0122 * q.z + 2.1889, 0.0122 * q.y + 0.0642 * q.z - 1.9362))
            continue
        loops = list(p.loop_indices)
        angs = [math.atan2(me.vertices[me.loops[i].vertex_index].co.y - cy,
                           me.vertices[me.loops[i].vertex_index].co.z - 23.54) for i in loops]
        if max(angs) - min(angs) > math.pi:  # across the seam underneath
            angs = [a + 2 * math.pi if a < 0 else a for a in angs]
        for i, a in zip(loops, angs):
            q = me.vertices[me.loops[i].vertex_index].co
            uv[i].uv = (a * 4.85 * AROUND * (1 if left else -1), 0.0641 * q.x - 1.352)

kit.finish(wood + bolsters + [seat, back, panels] + piping, sharp=50)
