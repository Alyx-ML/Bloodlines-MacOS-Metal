"""Build a front-load dumpster (models/scenery/trash/yellowdumpster, greendumpster) anew as a
real one: steel walls with thickness and rounded corners, a rounded rim, hollow fork
pockets along the sides, ribs across the front, skid rails underneath and four swivel
casters, keeping the game's own textures.

    Blender --background --python tools/blender/prop_dumpster.py -- tools/props/yellowdumpster.json

The recipe names the extracted model (tools/mdl_extract.py):
    {"model": "models/scenery/trash/yellowdumpster/yellowdumpster.mdl", "method": "build"}
The green dumpster is the same model 0.954 times the size ("scale": 0.954): it is built at the
yellow one's size and scaled down at the end.
The new parts fill the original's place (x -27 at the front to 25.3, y -48.6 to 48.2 with
the pockets out to 54.3, the top sloping from z 57 to 67.3). Each takes one of the
original's materials (the painted outside, the rusty inside and underside, the casters)
and its UVs from the nearest point of the original's faces of that material (Blender's
Data Transfer, nearest face interpolated), so the game's own pictures land where they did.

Writes build/props/<model>/<name>_remodel.obj, for tools/prop_pack.py, in the game's winding
(normals outward), and prints the counts.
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
src = os.path.join(ROOT, "build", "props", rel, name + ".obj")
dst = os.path.join(ROOT, "build", "props", rel, name + "_remodel.obj")
PAINT, RUST, WHEEL = name + "_clr", "rust1_clr", "dumpsterwheel_clr"
X0, X1, Y0, Y1 = -27.0, 25.3, -48.6, 48.2  # the body's outside
IX0, IX1, IY0, IY1, IZ0 = -22.9, 21.1, -47.5, 46.9, 6.3  # its inside
Z0, ZF, ZB = 4.8, 57.0, 67.3  # its bottom, and its top at the front and the back

bpy.ops.wm.read_factory_settings(use_empty=True)
bpy.ops.wm.obj_import(filepath=src, forward_axis="Y", up_axis="Z")
orig = bpy.context.selected_objects[0]
SCALE = recipe.get("scale", 1.0)
orig.data.transform(Matrix.Scale(1 / SCALE, 4))
orig_tris = len(orig.data.polygons)
for m in orig.data.materials:  # kept apart from the new materials' names
    m.name = "src_" + m.name
# the original split by material, one source of UVs each
sources = {}
for i, m in enumerate(orig.data.materials):
    ob = orig.copy()
    ob.data = orig.data.copy()
    bpy.context.collection.objects.link(ob)
    bm = bmesh.new()
    bm.from_mesh(ob.data)
    bmesh.ops.delete(bm, geom=[f for f in bm.faces if f.material_index != i], context="FACES")
    bm.to_mesh(ob.data)
    bm.free()
    sources[m.name[4:]] = ob
orig.hide_set(True)


def box(bm, x0, x1, y0, y1, z0, z1):
    r = bmesh.ops.create_cube(bm, size=1)["verts"]
    for v in r:
        v.co = Vector((x0 if v.co.x < 0 else x1, y0 if v.co.y < 0 else y1, z0 if v.co.z < 0 else z1))
    return r


def corners_round(bm, verts, radius, segments):
    """The vertical edges among verts rounded."""
    edges = list({e for v in verts for e in v.link_edges
                  if abs(e.verts[0].co.z - e.verts[1].co.z) > 1 and abs(e.verts[0].co.x - e.verts[1].co.x) < 1e-4
                  and abs(e.verts[0].co.y - e.verts[1].co.y) < 1e-4})
    bmesh.ops.bevel(bm, geom=edges, offset=radius, segments=segments, profile=0.5, affect="EDGES", clamp_overlap=True)


def obj(bm, label):
    me = bpy.data.meshes.new(label)
    bm.to_mesh(me)
    bm.free()
    ob = bpy.data.objects.new(label, me)
    bpy.context.collection.objects.link(ob)
    return ob


def boolean(ob, other, op):
    m = ob.modifiers.new(op, "BOOLEAN")
    m.operation, m.object, m.solver = op, other, "EXACT"
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=m.name)
    bpy.data.objects.remove(other)


def slope(x0, x1, y0, y1, lift=0.0):
    """A wedge under the sloping top: everything of the body below it is kept."""
    bm = bmesh.new()
    v = [bm.verts.new(p) for p in ((x0, y0, -10), (x1, y0, -10), (x1, y0, ZB + lift), (x0, y0, ZF + lift))]
    w = [bm.verts.new((p.co.x, y1, p.co.z)) for p in v]
    for i in range(4):
        bm.faces.new((v[i], v[i - 1], w[i - 1], w[i]))
    bm.faces.new(v)
    bm.faces.new(list(reversed(w)))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return obj(bm, "slope")


# the body: a rounded box cut to the sloping top, hollowed to its inside
bm = bmesh.new()
corners_round(bm, box(bm, X0, X1, Y0, Y1, Z0, ZB + 5), 3.0, 3)
body = obj(bm, "body")
boolean(body, slope(X0 - 5, X1 + 5, Y0 - 5, Y1 + 5), "INTERSECT")
bm = bmesh.new()
corners_round(bm, box(bm, IX0, IX1, IY0, IY1, IZ0, ZB + 10), 1.5, 2)
boolean(body, obj(bm, "inside"), "DIFFERENCE")
# its rim and outer edges rounded a little
bev = body.modifiers.new("edges", "BEVEL")
bev.width, bev.segments, bev.limit_method, bev.angle_limit = 0.6, 2, "ANGLE", math.radians(40)
bev.use_clamp_overlap = True
bpy.context.view_layer.objects.active = body
bpy.ops.object.modifier_apply(modifier=bev.name)

# the fork pockets: hollow sleeves along both sides
parts = []
for ya, yb in ((-54.3, Y0 + 0.3), (Y1 - 0.3, 54.0)):
    bm = bmesh.new()
    box(bm, X0 + 0.5, X1 - 0.5, ya, yb, 36.4, 46.9)
    sleeve = obj(bm, "pocket")
    bm = bmesh.new()
    box(bm, X0 - 1, X1 + 1, ya + 0.9 if ya < 0 else ya + 0.6, yb - 0.6 if ya < 0 else yb - 0.9, 37.3, 46.0)
    boolean(sleeve, obj(bm, "hole"), "DIFFERENCE")
    parts.append((sleeve, PAINT))
# the ribs across the front, and the skid rails underneath
bm = bmesh.new()
for z0, z1 in ((17.2, 19.9), (37.9, 40.4)):
    box(bm, X0 - 1.4, X0 + 0.2, Y0 + 2.0, Y1 - 2.2, z0, z1)
for y in (-30.0, 30.0):
    box(bm, X0 + 1.5, X1 - 1.5, y - 1.6, y + 1.6, Z0 - 1.6, Z0 + 0.1)
parts.append((obj(bm, "ribs"), PAINT))
# the casters: a swivel plate, a fork and a wheel, where the original's stand
bm = bmesh.new()
WR, WW = 2.9, 2.0  # the wheel's radius and width
for cx, cy in ((18.0, 43.2), (-20.0, 43.2), (-20.0, -43.2), (18.0, -43.2)):
    box(bm, cx - 3.0, cx + 3.0, cy - 3.0, cy + 3.0, Z0 - 0.9, Z0)
    for s in (-1, 1):
        box(bm, cx - 2.2, cx + 2.2, cy + s * (WW / 2 + 0.2), cy + s * (WW / 2 + 0.7), -1.6 + WR - 0.6, Z0 - 0.9)
    w = bmesh.ops.create_cone(bm, cap_ends=True, segments=16, radius1=WR, radius2=WR, depth=WW)["verts"]
    bmesh.ops.rotate(bm, verts=w, cent=(0, 0, 0), matrix=Matrix.Rotation(math.pi / 2, 3, "X"))
    bmesh.ops.translate(bm, verts=w, vec=(cx + 0.8, cy, -1.6 + WR))
parts.append((obj(bm, "casters"), WHEEL))

# the body's faces: the inside and the underside rusty, the rest painted
mats = {n: bpy.data.materials.new(n) for n in (PAINT, RUST, WHEEL)}
body.data.materials.clear()  # the booleans leave an empty slot
for m in mats.values():
    body.data.materials.append(m)
for p in body.data.polygons:
    c, n = p.center, p.normal
    inner = IX0 - 0.05 < c.x < IX1 + 0.05 and IY0 - 0.05 < c.y < IY1 + 0.05 and c.z > IZ0 - 0.05
    under = n.z < -0.9 and c.z < Z0 + 0.05
    p.material_index = 1 if inner or under else 0
for ob, m in parts:
    ob.data.materials.clear()
    for k in (PAINT, RUST, WHEEL):
        ob.data.materials.append(mats[k])
    for p in ob.data.polygons:
        p.material_index = (PAINT, RUST, WHEEL).index(m)

# the rusty inside and the casters take the nearest UVs of the original's faces of their
# material (their textures are shared with other props and tile evenly); the painted faces
# get a layout of their own, and the original's paint is baked onto it
pieces, painted = [], []
for ob in [body] + [o for o, _ in parts]:
    for i, k in enumerate((PAINT, RUST, WHEEL)):
        if not any(p.material_index == i for p in ob.data.polygons):
            continue
        part = ob.copy()
        part.data = ob.data.copy()
        bpy.context.collection.objects.link(part)
        bm = bmesh.new()
        bm.from_mesh(part.data)
        bmesh.ops.delete(bm, geom=[f for f in bm.faces if f.material_index != i], context="FACES")
        bm.to_mesh(part.data)
        bm.free()
        part.data.uv_layers.new(name="UVMap")
        if k == PAINT:
            painted.append(part)
            continue
        dt = part.modifiers.new("uv", "DATA_TRANSFER")
        dt.object = sources[k]
        dt.use_loop_data, dt.data_types_loops, dt.loop_mapping = True, {"UV"}, "POLYINTERP_NEAREST"
        bpy.context.view_layer.objects.active = part
        bpy.ops.object.modifier_apply(modifier=dt.name)
        pieces.append(part)
    bpy.data.objects.remove(ob)

bpy.ops.object.select_all(action="DESELECT")
for ob in painted:
    ob.select_set(True)
bpy.context.view_layer.objects.active = painted[0]
bpy.ops.object.join()
paint = bpy.context.active_object
bpy.ops.object.mode_set(mode="EDIT")
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.uv.smart_project(angle_limit=math.radians(50), island_margin=0.004, area_weight=0.0)
bpy.ops.object.mode_set(mode="OBJECT")
scene = bpy.context.scene
scene.render.engine = "CYCLES"
scene.cycles.device = "GPU"
scene.cycles.samples = 4
scene.render.bake.margin = 8
scene.render.bake.use_selected_to_active = True
scene.render.bake.cage_extrusion = 1.5
scene.render.bake.max_ray_distance = 8.0
scene.render.bake.use_pass_direct = scene.render.bake.use_pass_indirect = False
scene.render.bake.use_pass_color = True
SIZE = recipe.get("texture", 1024)
img = bpy.data.images.new(PAINT, SIZE, SIZE, alpha=False)
mats[PAINT].use_nodes = True
tex = mats[PAINT].node_tree.nodes.new("ShaderNodeTexImage")
tex.image = img
mats[PAINT].node_tree.nodes.active = tex
bpy.ops.object.select_all(action="DESELECT")
sources[PAINT].hide_set(False)
sources[PAINT].select_set(True)
paint.select_set(True)
bpy.context.view_layer.objects.active = paint
bpy.ops.object.bake(type="DIFFUSE")
texdir = os.path.join(ROOT, "build", "textures", "maps", "all", "models", os.path.dirname(rel))
os.makedirs(texdir, exist_ok=True)
path = os.path.join(texdir, PAINT + "-replace.png")
img.filepath_raw, img.file_format = path, "PNG"
img.save()
print("wrote", path)
pieces.append(paint)
for ob in sources.values():
    bpy.data.objects.remove(ob)
bpy.data.objects.remove(orig)

bpy.ops.object.select_all(action="DESELECT")
for ob in pieces:
    ob.select_set(True)
bpy.context.view_layer.objects.active = pieces[0]
bpy.ops.object.join()
out = bpy.context.active_object
bm = bmesh.new()
bm.from_mesh(out.data)
bmesh.ops.triangulate(bm, faces=bm.faces)
bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=0.001)
# every closed piece turned outwards by its volume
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
    if sum((f.verts[0].co - c).dot((f.verts[1].co - c).cross(f.verts[2].co - c)) for f in piece) < 0:
        bmesh.ops.reverse_faces(bm, faces=piece)
bm.to_mesh(out.data)
bm.free()
out.data.transform(Matrix.Scale(SCALE, 4))
for p in out.data.polygons:
    p.use_smooth = True
out.data.set_sharp_from_angle(angle=math.radians(35))

print("materials", [m and m.name for m in out.data.materials],
      [sum(p.material_index == i for p in out.data.polygons) for i in range(len(out.data.materials))])
bpy.ops.object.select_all(action="DESELECT")
out.select_set(True)
bpy.ops.wm.obj_export(filepath=dst, export_selected_objects=True, forward_axis="Y", up_axis="Z",
                      export_triangulated_mesh=True, export_normals=True, export_uv=True,
                      export_materials=True, path_mode="STRIP")
# the game's winding (clockwise), the normals still outward, as the extracted model has them
text = open(dst).read()
text = re.sub(r"^f (.*)$", lambda m: "f " + " ".join(reversed(m.group(1).split())), text, flags=re.M)
text = re.sub(r"^mtllib .*$", "mtllib " + name + ".mtl", text, flags=re.M)
open(dst, "w").write(text)
print(f"{name}: {orig_tris} triangles -> {len(out.data.polygons)} triangles, {len(out.data.vertices)} vertices")
print(dst)
