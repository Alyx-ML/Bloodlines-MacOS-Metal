"""Build the street mailbox (models/scenery/street/mailbox/mailbox) anew: each end cap as a raised
rim with a rolled edge round a recessed panel, the panel in three sheets lapped where the picture
draws its seams, the legs and their brackets curved; rivet heads down the caps' flanges and along
the foot of the panels where the picture paints them; the body's roof truly round, its edge over
the drop opening rolled, the hopper's front lip beaded; on the plain side the logo band standing
proud as its own sheet, on the door side the plaque and the door parted by a groove and the door's
lock a real boss; a bent pull handle on the hopper's back wall; foot plates with their bolts (the
original is the same box in flat facets, its rivets, seams and lock only painted).

    Blender --background --python tools/blender/prop_mailbox.py -- tools/props/mailbox.json

Recipe: {"model": "models/scenery/street/mailbox/mailbox.mdl", "method": "build"}

Measured from the original: the caps 2.34 deep (y -11.26 to -8.92 and 8.97 to 11.31), their arch a
half circle of r 11.66 about z 15.88, their sides down to z -13.81 and the legs on to -27.03, the
legs 2 wide with a bracket curving in to the bottom edge at x 7.49; the picture of the cap's face
laid flat on it (u 0.7395 + 0.01735 x, mirrored on the back cap, v 0.6864 + 0.0114 z) and the bar
along the strip's foot round its flanges (u by height, v across). The body between them: the
plain side x 11.23 to 11.39, the roof r 11.39 about z 15.67 round to the drop opening's edge at
110 degrees, the hood under it to the back wall at x -2.05, the hopper's floor down to x -11.14,
the door side x -11.39 to -11.23, each face with the original's mapping where it lies. The
painted seams, rivets and lock are found in the picture and the real ones put on them.
"""
import math
import os
import sys

import bmesh
from mathutils import Matrix, Vector

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import prop_kit as kit  # noqa: E402

ctx = kit.load()
MAT = "mail2"
T = 2.34  # the caps' depth
ROLL = 0.35  # the caps' rolled edge
AR, AZ = 11.66, 15.88  # the caps' arch
PX, PB = 9.2, -12.4  # the recessed panel's half width and foot
LAPS = (-3.6, 8.65)  # the panel's seams; the sheet between them stands proud
DEEP, PROUD = 0.25, 0.19  # the sheets' depth behind the rim


def lerp(a, b, t):
    return a + (b - a) * t


def table(pts, x):
    """Piecewise linear through (x, y) points, held at the ends."""
    if x <= pts[0][0]:
        return pts[0][1]
    for (x0, y0), (x1, y1) in zip(pts, pts[1:]):
        if x <= x1:
            return lerp(y0, y1, (x - x0) / (x1 - x0))
    return pts[-1][1]


def offset(loop, d):
    """A closed (x, z) loop, anticlockwise, moved inward by d (mitred corners)."""
    out = []
    n = len(loop)
    for i in range(n):
        p, a, b = Vector(loop[i]), Vector(loop[i - 1]), Vector(loop[(i + 1) % n])
        e1, e2 = (p - a).normalized(), (b - p).normalized()
        n1, n2 = Vector((-e1.y, e1.x)), Vector((-e2.y, e2.x))
        m = n1 + n2
        out.append(tuple(p + m * (d / (1 + n1.dot(n2)))))
    return out


def ellipse(cx, cz, rx, rz, a0, a1, n):
    return [(cx + rx * math.cos(math.radians(lerp(a0, a1, k / n))), cz + rz * math.sin(math.radians(lerp(a0, a1, k / n))))
            for k in range(n + 1)]


# the cap's outline, anticlockwise seen from its face (x right, z up)
arch = [(AR * math.cos(math.radians(a)), AZ + AR * math.sin(math.radians(a))) for a in range(0, 181, 9)]
bracket = ellipse(7.49, -16.5, 1.71, 2.69, 0, 90, 4)  # from the leg's inner edge up to the bottom
OUTLINE = ([(11.5, -27.03), (11.55, -15.87), (11.56, -13.81)] + arch[:1] + arch[1:]
           + [(-11.56, -13.81), (-11.55, -15.87), (-11.5, -27.03), (-9.47, -26.96)]
           + [(-x, z) for x, z in bracket] + list(reversed(bracket)) + [(9.47, -26.96)])
OUTLINE[3] = (11.66, AZ)
PARC = [(PX * math.cos(math.radians(a)), AZ + PX * math.sin(math.radians(a))) for a in range(0, 181, 12)]


def cap(y0, dy):
    """One end cap, its face at y0, dy the way in."""
    side = 1 if y0 < 0 else -1  # the back cap's picture is mirrored
    bm = bmesh.new()
    keyed = {}

    def vert(x, z, depth):
        k = (round(x, 4), round(z, 4), round(depth, 4))
        if k not in keyed:
            keyed[k] = bm.verts.new((x, y0 + dy * depth, z))
        return keyed[k]

    def face(vs):
        vs = [v for i, v in enumerate(vs) if v is not vs[i - 1]]
        if len(vs) >= 3:
            bm.faces.new(vs)

    # the roll from the flange round onto the face, the flange back to the inner face
    rings = [[vert(x, z, ROLL * (1 - math.sin(math.radians(t)))) for x, z in offset(OUTLINE, ROLL * (1 - math.cos(math.radians(t))))]
             for t in (0, 30, 60, 90)]
    rings.insert(0, [vert(x, z, T) for x, z in OUTLINE])
    for r0, r1 in zip(rings, rings[1:]):
        for i in range(len(OUTLINE)):
            face((r0[i - 1], r0[i], r1[i], r1[i - 1]))
    face(list(reversed(rings[0])))  # the inner face
    # the panel: three sheets, the middle one proud, lapped where the picture's seams are
    lo, hi = LAPS
    top = [(PX, hi)] + PARC + [(-PX, hi)]
    face([vert(x, z, DEEP) for x, z in top])
    face([vert(x, z, PROUD) for x, z in ((PX, lo), (PX, hi), (-PX, hi), (-PX, lo))])
    face([vert(x, z, DEEP) for x, z in ((PX, PB), (PX, lo), (-PX, lo), (-PX, PB))])
    for z, below, above in ((lo, DEEP, PROUD), (hi, PROUD, DEEP)):
        face((vert(PX, z, below), vert(PX, z, above), vert(-PX, z, above), vert(-PX, z, below)))
    # the step up from the panel to the rim, round the panel's edge
    edge = ([(PX, PB, DEEP), (PX, lo, DEEP), (PX, lo, PROUD), (PX, hi, PROUD), (PX, hi, DEEP)]
            + [(x, z, DEEP) for x, z in PARC]
            + [(-PX, hi, DEEP), (-PX, hi, PROUD), (-PX, lo, PROUD), (-PX, lo, DEEP), (-PX, PB, DEEP)])
    flat = []  # the outline without its repeats, to be moved out
    for x, z, _ in edge:
        if not flat or (x, z) != flat[-1]:
            flat.append((x, z))
    moved = dict(zip(flat, offset(flat, -0.2)))
    lip = [vert(*moved[(x, z)], 0.0) for x, z, _ in edge]
    inner = [vert(x, z, d) for x, z, d in edge]
    for i in range(len(edge)):
        face((inner[i - 1], inner[i], lip[i], lip[i - 1]))
    # the rim's face, between the roll and the step
    rim = [e for i in range(len(OUTLINE)) for e in [bm.edges.get((rings[-1][i - 1], rings[-1][i]))]]
    seen = []
    for v in lip:
        if not seen or v is not seen[-1]:
            seen.append(v)
    rim += [bm.edges.get((seen[i - 1], seen[i])) or bm.edges.new((seen[i - 1], seen[i])) for i in range(len(seen))]
    bmesh.ops.triangle_fill(bm, use_beauty=True, use_dissolve=False, edges=rim, normal=Vector((0, -dy, 0)))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)

    uvl = bm.loops.layers.uv.verify()
    for f in bm.faces:
        for loop in f.loops:
            x, y, z = loop.vert.co
            if abs(f.normal.y) > 0.6:  # the face's picture
                loop[uvl].uv = (0.7395 + side * 0.01735 * x, 0.6864 + 0.0114 * z)
            else:  # the bar along the strip's foot
                if z > AZ:
                    a = math.atan2(z - AZ, abs(x))
                    u = max(0.224 - 0.01748 * AR * a, 0.02)
                else:
                    u = min(0.224 + (AZ - z) * 0.01748, 0.975)
                loop[uvl].uv = (u, 0.015 + 0.035 * min(max((y - y0) * dy / T, 0.0), 1.0))
    return kit.mesh(bm, "cap", MAT)


# --- the body, a section carried from one cap to the other ---------------------------------------
Y0, Y1 = -9.2, 9.16


def t_of(y):
    return (y - Y0) / (Y1 - Y0)


def xp(z):  # the plain side's lean
    return 11.23 + (z + 13.81) * 0.16 / 29.48


def xm(z):  # the door side's
    return -11.23 - (z + 13.81) * 0.16 / 29.48


def uv_plain(x, z, y):
    s = (z + 13.81) / 29.48
    return (lerp(0.079, 0.062, s) + t_of(y) * lerp(0.295, 0.325, s), 0.517 + (z + 13.81) * 0.01123)


ROOF_V = [(0, 0.848), (25.7, 0.899), (51.5, 0.962), (77.2, 0.989), (102.8, 0.951), (110.4, 0.899)]
ROOF_U = [(0, (0.062, 0.387)), (51.5, (0.065, 0.380)), (77.2, (0.069, 0.374)), (110.4, (0.064, 0.383))]


def uv_roof(x, z, y):
    a = math.degrees(math.atan2(z - 15.67, x))
    lo = table([(k, u[0]) for k, u in ROOF_U], a)
    hi = table([(k, u[1]) for k, u in ROOF_U], a)
    return (lerp(lo, hi, t_of(y)), table(ROOF_V, a))


def uv_hood(x, z, y):  # the rolled edge and the hood under it, v along them
    return (0.775 + t_of(y) * 0.196, hood_v(x, z))


def uv_wall(x, z, y):
    return (0.775 + t_of(y) * 0.192, 0.101 + (z - 17.54) / (26.21 - 17.54) * 0.167)


def uv_floor(x, z, y):
    return (0.882 - t_of(y) * 0.276, 0.364 + (x + 11.14) / 9.04 * 0.136)


def uv_bead(x, z, y):
    return (0.887 - t_of(y) * 0.285, 0.364 + (16.78 - z) / 1.11 * 0.017)


def uv_door(x, z, y):
    return (0.218 + (15.67 - z) * 0.01764, 0.318 - t_of(y) * 0.268)


def uv_bottom(x, z, y):
    return (0.780 + t_of(y) * 0.176, 0.184 - x * 0.00784)


# the roof's edge over the drop opening rolled under, then the hood up to the back wall
EA = 110.4
A = Vector((11.39 * math.cos(math.radians(EA)), 15.67 + 11.39 * math.sin(math.radians(EA))))
NA = Vector((math.cos(math.radians(EA)), math.sin(math.radians(EA))))
TA = Vector((-NA.y, NA.x))
roll = [tuple(A - NA * 0.3 + 0.3 * (NA * math.cos(math.radians(p)) + TA * math.sin(math.radians(p)))) for p in range(45, 181, 45)]
hood = roll + [(-3.42, 25.61), (-2.05, 26.21)]
pts = [tuple(A)] + hood
lens = [0.0]
for p, q in zip(pts, pts[1:]):
    lens.append(lens[-1] + math.dist(p, q))
hood_v = kit.along([(x, z, lerp(0.258, 0.218, min(l / lens[-2], 1.0)) if i < len(pts) - 1 else 0.115)
                    for i, ((x, z), l) in enumerate(zip(pts, lens))])

lo, hi = -3.84, 8.33  # the plain side's seams, read off its picture
SECTION = [
    ([(xp(-13.81), -13.81), (xp(lo), lo), (xp(lo) + 0.05, lo), (xp(hi) + 0.05, hi), (xp(hi), hi), (xp(15.67), 15.67)],
     uv_plain),
    ([(11.39 * math.cos(math.radians(a)), 15.67 + 11.39 * math.sin(math.radians(a)))
      for a in [EA * k / 18 for k in range(19)]], uv_roof),
    ([tuple(A)] + hood, uv_hood),
    ([(-2.05, 26.21), (-2.10, 17.54)], uv_wall),
    ([(-2.10, 17.54), (-10.95, 16.80)], uv_floor),
    ([(-10.95, 16.80)] + ellipse(-11.18, 16.36, 0.42, 0.42, 90, 235, 5) + [(xm(15.67), 15.67)], uv_bead),
    # the door side: the plaque, a groove, the door standing proud down to the bottom
    ([(xm(15.67), 15.67), (xm(8.3), 8.3), (xm(8.1) + 0.12, 8.1), (xm(7.9) - 0.05, 7.9),
      (xm(-13.55) - 0.05, -13.55), (xm(-13.65), -13.65), (xm(-13.81), -13.81)], uv_door),
    ([(xm(-13.81), -13.81), (xp(-13.81), -13.81)], uv_bottom),
]

bm = bmesh.new()
uvl = bm.loops.layers.uv.verify()
keyed = {}


def bvert(x, z, y):
    k = (round(x, 4), round(z, 4), y)
    if k not in keyed:
        keyed[k] = bm.verts.new((x, y, z))
    return keyed[k]


for line, uvf in SECTION:
    for (x0, z0), (x1, z1) in zip(line, line[1:]):
        if (round(x0, 4), round(z0, 4)) == (round(x1, 4), round(z1, 4)):
            continue
        f = bm.faces.new((bvert(x0, z0, Y0), bvert(x1, z1, Y0), bvert(x1, z1, Y1), bvert(x0, z0, Y1)))
        for loop in f.loops:
            x, y, z = loop.vert.co
            loop[uvl].uv = uvf(x, z, y)
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
probe = min(bm.faces, key=lambda f: (f.calc_center_median() - Vector((12, 0, 0))).length)
if probe.normal.x < 0:
    bmesh.ops.reverse_faces(bm, faces=bm.faces)
body = kit.mesh(bm, "body", MAT)


# --- small parts, mapped from the nearest of the original --------------------------------------
def rivet(bm, c, n, r=0.2, h=0.13, sides=6):
    """A domed head on a surface at c facing n, its foot sunk a little."""
    n = n.normalized()
    a = n.orthogonal().normalized()
    b = n.cross(a)
    ring = lambda rad, up: [bm.verts.new(c + n * up + rad * (math.cos(2 * math.pi * k / sides) * a
                                                              + math.sin(2 * math.pi * k / sides) * b))
                            for k in range(sides)]
    r0, r1 = ring(r, -0.03), ring(r * 0.75, h * 0.7)
    tip = bm.verts.new(c + n * h)
    for k in range(sides):
        j = (k + 1) % sides
        bm.faces.new((r0[k], r0[j], r1[j], r1[k]))
        bm.faces.new((r1[k], r1[j], tip))


small = bmesh.new()
for y0, dy in ((-11.26, 1), (11.31, -1)):
    yb = y0 + dy * T / 2
    for sx in (1, -1):
        for z in (12.3, 8.4, 4.5, 0.6, -3.3, -7.2, -11.1, -15.0, -18.2, -21.2, -24.2):
            xo = table([(-27.03, 11.5), (-15.87, 11.55), (-13.81, 11.56), (15.88, 11.66)], z)
            rivet(small, Vector((sx * xo, yb, z)), Vector((sx, 0, 0)))
    for a in range(0, 10):
        th = math.radians(13.5 + 17 * a)
        rivet(small, Vector((AR * math.cos(th), yb, AZ + AR * math.sin(th))), Vector((math.cos(th), 0, math.sin(th))))
    for x in (-5.9, -1.8, 1.95, 5.9):  # along the rim's foot, under the panel
        rivet(small, Vector((x * (1 if y0 < 0 else -1), y0, -13.03)), Vector((0, -dy, 0)))
for y in (-5.4, -2.3, 0.1, 2.5, 5.3):  # the plain side's foot
    rivet(small, Vector((xp(-13.1), y, -13.1)), Vector((1, 0, 0)))

# the door's lock: a boss with a chamfered face and the key's slot sunk in it
LOCK = Vector((xm(4.8) - 0.05, 0.0, 4.8))
lb = bmesh.new()
boss = [(0.5, -0.02), (0.5, 0.12), (0.42, 0.2), (0.16, 0.2), (0.16, 0.14)]
rings = [[lb.verts.new(LOCK + Vector((-h, r * math.cos(2 * math.pi * k / 10), r * math.sin(2 * math.pi * k / 10))))
          for k in range(10)] for r, h in boss]
for r0, r1 in zip(rings, rings[1:]):
    for k in range(10):
        lb.faces.new((r0[k], r0[(k + 1) % 10], r1[(k + 1) % 10], r1[k]))
lb.faces.new(rings[-1])
back = lb.faces.new(list(reversed(rings[0])))  # closed only to be turned outward, then opened
bmesh.ops.recalc_face_normals(lb, faces=lb.faces)
lb.faces.remove(back)
lock = kit.mesh(lb, "lock", MAT)

# the feet: a plate under each leg reaching in under the box, a bolt through it
for y0, dy in ((-11.26, 1), (11.31, -1)):
    for sx in (1, -1):
        ya, yb = y0 - dy * 0.15, y0 + dy * (T + 1.5)
        x0, x1 = sorted((sx * 9.25, sx * 11.75))
        bmesh.ops.create_cube(small, size=1.0, matrix=Matrix.LocRotScale(
            Vector(((x0 + x1) / 2, (ya + yb) / 2, -26.915)), None, Vector((x1 - x0, abs(yb - ya), 0.23))))
        c = Vector((sx * 10.5, y0 + dy * (T + 0.75), -26.8))
        hexa = [[small.verts.new(c + Vector((0.24 * math.cos(math.pi * k / 3), 0.24 * math.sin(math.pi * k / 3), h)))
                 for k in range(6)] for h in (-0.02, 0.17)]
        for k in range(6):
            small.faces.new((hexa[0][k], hexa[0][(k + 1) % 6], hexa[1][(k + 1) % 6], hexa[1][k]))
        small.faces.new(hexa[1])
parts = kit.mesh(small, "rivets", MAT)

# the pull handle on the hopper's back wall: two arms out and a grip along it, eased round
path = kit.chaikin([(-1.95, -2.0), (-3.25, -2.0), (-3.25, 2.3), (-1.95, 2.3)], 2)
path = [Vector((x, y, 24.17)) for x, y in path]
hb = bmesh.new()
rings = []
for i, p in enumerate(path):
    t = (path[min(i + 1, len(path) - 1)] - path[max(i - 1, 0)]).normalized()
    side = t.cross(Vector((0, 0, 1))).normalized()
    rings.append([hb.verts.new(p + 0.13 * math.cos(2 * math.pi * k / 8) * side + Vector((0, 0, 0.2 * math.sin(2 * math.pi * k / 8))))
                  for k in range(8)])
for r0, r1 in zip(rings, rings[1:]):
    for k in range(8):
        hb.faces.new((r0[k], r1[k], r1[(k + 1) % 8], r0[(k + 1) % 8]))
handle = kit.mesh(hb, "handle", MAT)

for ob in (parts, lock, handle):
    kit.transfer_uvs(ob)
kit.finish([cap(-11.26, 1), cap(11.31, -1), body, parts, lock, handle], sharp=40)
