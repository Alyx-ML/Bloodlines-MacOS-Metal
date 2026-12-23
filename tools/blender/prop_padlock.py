"""Build the padlock (models/scenery/misc/padlock1) anew as a real one: an old lever padlock
of two riveted iron plates around a band, a keyhole boss and a round steel shackle, with
its own texture and envmap mask baked from procedural materials.

    Blender --background --python tools/blender/prop_padlock.py -- tools/props/padlock1.json

The recipe names the model (extracted with tools/mdl_extract.py --jointed) and the shape:
    {"model": "models/scenery/misc/padlock1/padlock1.mdl", "method": "build", "jointed": true,
     "center": 0.19, "legs": [-2.0, 2.38], "bar": 0.38, "top": 5.62, "texture": 1024}
The body fills the original's place (x -3.8 to 4.2, z -5.27 to 2.05, 1.6 thick) and the
shackle's legs stand at "legs" (x), where the original's do, so the renderer ties each new
point to the right part (body or shackle, prop_remodel.c: the bones of the nearest point
of the original) and the shackle still swings open when the lock is picked. Detail is sized
to stay light: outline points 0.03 units apart at most from the smooth curve, 12 sides
round the shackle.

Writes build/props/<model>/<name>_remodel.obj (for tools/prop_pack.py, in the game's
winding, normals outward) and the texture and mask as -replace pictures in
build/textures/maps/all/<texture>-replace.png (for tools/tex_pack.py), and prints the counts.
"""
import json
import math
import os
import re
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")

recipe = json.load(open(sys.argv[sys.argv.index("--") + 1]))
rel = os.path.splitext(recipe["model"])[0][len("models/"):]
name = os.path.basename(rel)
dst = os.path.join(ROOT, "build", "props", rel, name + "_remodel.obj")
texdir = os.path.join(ROOT, "build", "textures", "maps", "all", "models", os.path.dirname(rel))
CX = recipe["center"]
LEFT, RIGHT = recipe["legs"]
BAR = recipe["bar"]
TOP = recipe["top"]
SIZE = recipe["texture"]
PLATE, HALF = 0.17, 0.8  # each plate's thickness (its inner face nearer the original's plates than its shackle); half the body's
TOL = 0.03

bpy.ops.wm.read_factory_settings(use_empty=True)


def chaikin(pts, n):
    for _ in range(n):
        out = []
        for i, a in enumerate(pts):
            b = pts[(i + 1) % len(pts)]
            out += [(0.75 * a[0] + 0.25 * b[0], 0.75 * a[1] + 0.25 * b[1]),
                    (0.25 * a[0] + 0.75 * b[0], 0.25 * a[1] + 0.75 * b[1])]
        pts = out
    return pts


def thin(pts, tol):
    """Douglas-Peucker on a closed loop: points within tol of the line between kept ones go."""
    def seg(a, b, p):
        ax, az, bx, bz, px, pz = *a, *b, *p
        dx, dz = bx - ax, bz - az
        t = max(0, min(1, ((px - ax) * dx + (pz - az) * dz) / (dx * dx + dz * dz or 1)))
        return math.hypot(ax + t * dx - px, az + t * dz - pz)

    def rec(lo, hi, keep):
        d, k = max((seg(pts[lo], pts[hi % len(pts)], pts[i]), i) for i in range(lo + 1, hi)) if hi - lo > 1 else (0, 0)
        if d > tol:
            rec(lo, k, keep)
            keep.append(k)
            rec(k, hi, keep)

    far = max(range(len(pts)), key=lambda i: math.dist(pts[0], pts[i]))
    keep = [0]
    rec(0, far, keep)
    keep.append(far)
    rec(far, len(pts), keep)
    return [pts[i] for i in keep]


def inset(pts, d):
    """The loop moved d inwards (counter-clockwise loop)."""
    out = []
    for i, p in enumerate(pts):
        a, b = pts[i - 1], pts[(i + 1) % len(pts)]
        n1 = Vector((-(p[1] - a[1]), p[0] - a[0])).normalized()
        n2 = Vector((-(b[1] - p[1]), b[0] - p[0])).normalized()
        n = (n1 + n2).normalized()
        s = d / max(0.3, n.dot(n1))
        out.append((p[0] + n.x * s, p[1] + n.y * s))
    return out


# the body's outline: half of it from the top's middle round the right side to the
# bottom's, mirrored about CX; counter-clockwise seen from the front (-y)
half = [(0, 2.05), (1.5, 1.95), (2.8, 1.75), (3.45, 1.2), (3.6, 0.4), (3.55, -0.5), (3.3, -1.25),
        (3.55, -2.0), (3.95, -2.9), (4.0, -3.7), (3.8, -4.5), (3.2, -5.05), (2.0, -5.22), (0, -5.27)]
loop = [(CX + u, z) for u, z in reversed(half)] + [(CX - u, z) for u, z in half[1:-1]]
loop = thin(chaikin(loop, 3), TOL)
area = sum(a[0] * b[1] - b[0] * a[1] for a, b in zip(loop, loop[1:] + loop[:1]))
if area < 0:
    loop.reverse()


def prism(bm, pts, y0, y1, caps=(True, True)):
    """A solid of the outline between y0 and y1; returns its faces."""
    a = [bm.verts.new((x, y0, z)) for x, z in pts]
    b = [bm.verts.new((x, y1, z)) for x, z in pts]
    faces = [bm.faces.new((a[i], a[i - 1], b[i - 1], b[i])) for i in range(len(pts))]
    if caps[0]:
        faces.append(bm.faces.new(a))
    if caps[1]:
        faces.append(bm.faces.new(list(reversed(b))))
    return faces


def finish(bm, obj_name, mat):
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    me = bpy.data.meshes.new(obj_name)
    bm.to_mesh(me)
    bm.free()
    ob = bpy.data.objects.new(obj_name, me)
    bpy.context.collection.objects.link(ob)
    me.materials.append(mat)
    return ob


iron = bpy.data.materials.new("iron")
steel = bpy.data.materials.new("steel")

# body: two plates with rounded outer edges, the band between them set in to show the seam
bm = bmesh.new()
plates = []
for y0, y1 in ((-HALF, -HALF + PLATE), (HALF - PLATE, HALF)):
    fs = prism(bm, loop, y0, y1)
    outer = -HALF if y0 < 0 else HALF
    plates.append(list({e for f in fs for e in f.edges
                        if len(e.link_faces) == 2 and all(abs(v.co.y - outer) < 1e-4 for v in e.verts)}))
for edges in plates:
    bmesh.ops.bevel(bm, geom=edges, offset=0.1, segments=2, profile=0.5, affect="EDGES", clamp_overlap=True)
# (reaching well into the plates, nearer them than the shackle, so it moves with the body)
prism(bm, inset(loop, 0.09), -HALF + PLATE - 0.08, HALF - PLATE + 0.08, caps=(False, False))
# the keyhole's boss on the front plate
KZ = -2.45
boss = bmesh.ops.create_circle(bm, cap_ends=True, segments=20, radius=0.62)["verts"]
bmesh.ops.transform(bm, verts=boss, matrix=Matrix.Rotation(math.radians(90), 4, "X"))
bmesh.ops.translate(bm, verts=boss, vec=(CX, -HALF - 0.08, KZ))
cap = list({f for v in boss for f in v.link_faces})
ext = bmesh.ops.extrude_face_region(bm, geom=cap)
bmesh.ops.translate(bm, verts=[v for v in ext["geom"] if isinstance(v, bmesh.types.BMVert)], vec=(0, 0.1, 0))
body = finish(bm, "body", iron)
# the boss's rim rounded a little
bev = body.modifiers.new("boss", "BEVEL")
bev.width, bev.segments, bev.limit_method, bev.angle_limit = 0.03, 1, "ANGLE", math.radians(60)
bpy.context.view_layer.objects.active = body
bpy.ops.object.modifier_apply(modifier=bev.name)

# the keyhole cut through the boss into the plate: a round top over a tapering slot
bm = bmesh.new()
hole = [(CX + 0.19 * math.cos(t), KZ + 0.2 + 0.19 * math.sin(t))
        for t in (math.radians(a) for a in range(-60, 241, 20))]
hole += [(CX - 0.15, KZ - 0.42), (CX + 0.15, KZ - 0.42)]
hole = list(reversed(hole))
prism(bm, hole, -HALF - 0.3, -HALF + 0.14)
cutter = finish(bm, "cutter", iron)
cut = body.modifiers.new("keyhole", "BOOLEAN")
cut.operation, cut.object, cut.solver = "DIFFERENCE", cutter, "EXACT"
bpy.ops.object.modifier_apply(modifier=cut.name)
bpy.data.objects.remove(cutter)

# rivets: low domes on both plates
RIVETS = [(-2.75, 0.75), (2.75, 0.75), (-3.05, -3.55), (3.05, -3.55), (0, -4.45)]
bm = bmesh.new()
for u, z in RIVETS:
    for side in (-1, 1):
        r = bmesh.ops.create_uvsphere(bm, u_segments=8, v_segments=4, radius=1)["verts"]
        bmesh.ops.delete(bm, geom=[v for v in r if v.co.z < -1e-4], context="VERTS")
        r = [v for v in r if v.is_valid]
        bmesh.ops.scale(bm, verts=r, vec=(0.3, 0.3, 0.17))
        bmesh.ops.transform(bm, verts=r, matrix=Matrix.Rotation(math.radians(-90 * side), 4, "X"))
        bmesh.ops.translate(bm, verts=r, vec=(CX + u, side * (HALF - 0.02), z))
rivets = finish(bm, "rivets", iron)

# the shackle: a round bar up the legs and over the arch, its ends inside the body
R = (RIGHT - LEFT) / 2
mid = (LEFT + RIGHT) / 2
zc = TOP - BAR - R
path = [(LEFT, 0.5), (LEFT, zc)]
path += [(mid - R * math.cos(t), zc + R * math.sin(t)) for t in (math.pi * k / 14 for k in range(1, 14))]
path += [(RIGHT, zc), (RIGHT, 1.0)]
bm = bmesh.new()
rings = []
for i, (x, z) in enumerate(path):
    a = Vector((*path[max(i - 1, 0)],))
    b = Vector((*path[min(i + 1, len(path) - 1)],))
    t = (b - a).normalized()
    n = Vector((-t.y, t.x))  # in the x-z plane, across the bar
    ring = []
    for k in range(12):
        s = 2 * math.pi * k / 12
        ring.append(bm.verts.new((x + n.x * BAR * math.cos(s), BAR * math.sin(s), z + n.y * BAR * math.cos(s))))
    rings.append(ring)
for r0, r1 in zip(rings, rings[1:]):
    for k in range(12):
        bm.faces.new((r0[k], r0[k - 1], r1[k - 1], r1[k]))
bm.faces.new(rings[0])
bm.faces.new(list(reversed(rings[-1])))
shackle = finish(bm, "shackle", steel)

# --- materials, baked into the texture and the envmap mask ---


def node(nt, kind, **kw):
    n = nt.nodes.new(kind)
    for k, v in kw.items():
        setattr(n, k, v)
    return n


def ramp(nt, src, a, b, ca=(0, 0, 0, 1), cb=(1, 1, 1, 1)):
    r = node(nt, "ShaderNodeValToRGB")
    r.color_ramp.elements[0].position, r.color_ramp.elements[0].color = a, ca
    r.color_ramp.elements[1].position, r.color_ramp.elements[1].color = b, cb
    nt.links.new(src, r.inputs[0])
    return r.outputs[0]


def mix(nt, fac, a, b):
    m = node(nt, "ShaderNodeMix", data_type="RGBA", blend_type="MIX")
    nt.links.new(fac, m.inputs[0])
    for sock, v in ((m.inputs[6], a), (m.inputs[7], b)):
        if isinstance(v, tuple):
            sock.default_value = v
        else:
            nt.links.new(v, sock)
    return m.outputs[2]


def noise(nt, scale, detail=6, rough=0.6, w=0.0):
    n = node(nt, "ShaderNodeTexNoise")
    n.noise_dimensions = "4D"
    n.inputs["Scale"].default_value, n.inputs["Detail"].default_value = scale, detail
    n.inputs["Roughness"].default_value, n.inputs["W"].default_value = rough, w
    return n.outputs["Fac"]


def build(mat, metal):
    """Colour and mask: dark iron or steel, green patina in patches, rust in hollows and
    spots, the edges worn bright."""
    mat.use_nodes = True
    nt = mat.node_tree
    nt.nodes.clear()
    out = node(nt, "ShaderNodeOutputMaterial")
    bsdf = node(nt, "ShaderNodeBsdfPrincipled")
    emit = node(nt, "ShaderNodeEmission")
    base_a, base_b = ((0.07, 0.07, 0.075, 1), (0.24, 0.23, 0.22, 1)) if metal else ((0.04, 0.035, 0.03, 1), (0.2, 0.175, 0.15, 1))
    col = mix(nt, noise(nt, 30, 8, 0.7), base_a, base_b)
    patina = ramp(nt, noise(nt, 2.5, 6, 0.65, 1.3), 0.52 if not metal else 0.6, 0.68 if not metal else 0.74)
    col = mix(nt, patina, col, (0.1, 0.18, 0.14, 1))
    ao = node(nt, "ShaderNodeAmbientOcclusion", samples=16, only_local=True)
    ao.inputs["Distance"].default_value = 0.45
    hollow = ramp(nt, ao.outputs["AO"], 0.55, 0.95, (1, 1, 1, 1), (0, 0, 0, 1))
    spots = ramp(nt, noise(nt, 14, 4, 0.5, 2.7), 0.56, 0.66)
    rust = node(nt, "ShaderNodeMath", operation="MAXIMUM")
    nt.links.new(hollow, rust.inputs[0])
    nt.links.new(spots, rust.inputs[1])
    col = mix(nt, rust.outputs[0], col, (0.15, 0.08, 0.045, 1))
    bev = node(nt, "ShaderNodeBevel", samples=8)
    bev.inputs["Radius"].default_value = 0.07
    geo = node(nt, "ShaderNodeNewGeometry")
    dot = node(nt, "ShaderNodeVectorMath", operation="DOT_PRODUCT")
    nt.links.new(bev.outputs[0], dot.inputs[0])
    nt.links.new(geo.outputs["Normal"], dot.inputs[1])
    edge = ramp(nt, dot.outputs["Value"], 0.9, 0.99, (1, 1, 1, 1), (0, 0, 0, 1))
    wear = node(nt, "ShaderNodeMath", operation="MULTIPLY")
    nt.links.new(edge, wear.inputs[0])
    nt.links.new(ramp(nt, noise(nt, 9, 5, 0.6, 4.1), 0.35, 0.6), wear.inputs[1])
    col = mix(nt, wear.outputs[0], col, (0.42, 0.4, 0.36, 1))
    speck = ramp(nt, noise(nt, 120, 2, 0.5, 5.5), 0.58, 0.66)
    col = mix(nt, speck, col, (0.04, 0.035, 0.03, 1))
    nt.links.new(col, bsdf.inputs["Base Color"])
    # the mask: worn metal shines, bare iron a little, rust and patina hardly
    m = mix(nt, wear.outputs[0], (0.3, 0.3, 0.3, 1) if metal else (0.16, 0.16, 0.16, 1), (0.8, 0.8, 0.8, 1))
    m = mix(nt, patina, m, (0.06, 0.06, 0.06, 1))
    m = mix(nt, rust.outputs[0], m, (0.02, 0.02, 0.02, 1))
    nt.links.new(m, emit.inputs["Color"])
    nt.links.new(bsdf.outputs[0], out.inputs["Surface"])
    return nt, out, bsdf, emit


# one mesh, one UV map for all of it
for ob in (body, rivets, shackle):
    ob.select_set(True)
bpy.context.view_layer.objects.active = body
bpy.ops.object.join()
obj = bpy.context.active_object
bpy.ops.object.mode_set(mode="EDIT")
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.mesh.quads_convert_to_tris(quad_method="BEAUTY", ngon_method="BEAUTY")
# every closed piece turned outwards by its volume (the plates' hollow outlines and the
# boolean leave Blender's own guess wrong on some)
bm = bmesh.from_edit_mesh(obj.data)
seen = set()
for f0 in bm.faces:
    if f0 in seen:
        continue
    piece, todo = [], [f0]
    seen.add(f0)
    while todo:
        f = todo.pop()
        piece.append(f)
        for e in f.edges:
            for g in e.link_faces:
                if g not in seen:
                    seen.add(g)
                    todo.append(g)
    bmesh.ops.recalc_face_normals(bm, faces=piece)
    c = sum((v.co for f in piece for v in f.verts), Vector()) / sum(len(f.verts) for f in piece)
    vol = sum((f.verts[0].co - c).dot((f.verts[1].co - c).cross(f.verts[2].co - c)) for f in piece)
    if vol < 0:
        bmesh.ops.reverse_faces(bm, faces=piece)
bmesh.update_edit_mesh(obj.data)
bpy.ops.uv.smart_project(angle_limit=math.radians(60), island_margin=0.004, area_weight=0.0)
bpy.ops.object.mode_set(mode="OBJECT")
for p in obj.data.polygons:
    p.use_smooth = True
obj.data.set_sharp_from_angle(angle=math.radians(35))

scene = bpy.context.scene
scene.render.engine = "CYCLES"
scene.cycles.device = "GPU"
scene.cycles.samples = 64
scene.render.bake.margin = 8
os.makedirs(texdir, exist_ok=True)
graphs = [build(m, m is steel) for m in (iron, steel)]
for kind, suffix in (("DIFFUSE", ""), ("EMIT", "_spec")):
    img = bpy.data.images.new(name + suffix, SIZE, SIZE, alpha=False)
    for nt, out, bsdf, emit in graphs:
        nt.links.new((bsdf if kind == "DIFFUSE" else emit).outputs[0], out.inputs["Surface"])
        t = node(nt, "ShaderNodeTexImage", image=img)
        nt.nodes.active = t
    if kind == "DIFFUSE":
        scene.render.bake.use_pass_direct = scene.render.bake.use_pass_indirect = False
        scene.render.bake.use_pass_color = True
    bpy.ops.object.bake(type=kind)
    path = os.path.join(texdir, name + suffix + "-replace.png")
    img.filepath_raw, img.file_format = path, "PNG"
    img.save()
    print("wrote", path)

# all of it under the game's material, for tools/prop_pack.py
mat = bpy.data.materials.new(name)
obj.data.materials.clear()
obj.data.materials.append(mat)
bpy.ops.object.select_all(action="DESELECT")
obj.select_set(True)
bpy.ops.wm.obj_export(filepath=dst, export_selected_objects=True, forward_axis="Y", up_axis="Z",
                      export_triangulated_mesh=True, export_normals=True, export_uv=True,
                      export_materials=True, path_mode="STRIP")
# the game's winding (clockwise), the normals still outward, as the extracted model has them
text = open(dst).read()
text = re.sub(r"^f (.*)$", lambda m: "f " + " ".join(reversed(m.group(1).split())), text, flags=re.M)
text = re.sub(r"^mtllib .*$", "mtllib " + name + ".mtl", text, flags=re.M)
open(dst, "w").write(text)
print(f"{name}: {len(obj.data.polygons)} triangles, {len(obj.data.vertices)} vertices; outline {len(loop)} points")
print(dst)
