"""Build the card-access door lock (models/scenery/misc/lock/lock and lock_left) anew as a
real one: a dark satin metal escutcheon with a dark card-reader panel and its indicator light,
a card slot, a round rose and neck, a lever with a return to the door, and a key override
cylinder below, with its own texture baked from procedural materials.

    Blender --background --python tools/blender/prop_doorlock.py -- tools/props/lock.json

The recipe names the model (extracted with tools/mdl_extract.py --jointed) and which way
the lever points:
    {"model": "models/scenery/misc/lock/lock.mdl", "method": "build", "jointed": true,
     "lever": -1, "texture": 1024}
Every part stands where the original's does (plate x -1.6 to 3.08, z -5.28 to 6.29, 0.49
proud of the door; lever hub at x 0.665, z 1.115; lever out to x -4.5 or 5.79), so the
renderer ties each new point to the right bone (prop_remodel.c: those of the nearest point
of the original) and the lever still turns when the door is opened. The indicator light
keeps the game's lockred material and UVs, so the model's skin still turns it green.

Writes build/props/<model>/<name>_remodel.obj (for tools/prop_pack.py, in the game's
winding, normals outward) and the texture as build/textures/maps/all/<texture>-replace.png
(for tools/tex_pack.py; both models share it), and prints the counts.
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
SIDE = recipe["lever"]  # -1: the lever points to -x (lock), 1: to +x (lock_left)
SIZE = recipe["texture"]
X0, X1, Z0, Z1, DEPTH = -1.6, 3.08, -5.28, 6.29, 0.49  # the plate, as the original's
HX, HZ = 0.665, 1.115  # the lever's hub
REACH = 5.5  # the lever's straight run from the hub is 0.86 of this, then its return

bpy.ops.wm.read_factory_settings(use_empty=True)


def rounded_rect(x0, x1, z0, z1, r, n):
    """A rounded rectangle's outline, counter-clockwise seen from the front (+y)."""
    pts = []
    for cx, cz, a0 in ((x1 - r, z0 + r, -90), (x1 - r, z1 - r, 0), (x0 + r, z1 - r, 90), (x0 + r, z0 + r, 180)):
        for k in range(n + 1):
            a = math.radians(a0 + 90 * k / n)
            pts.append((cx + r * math.cos(a), cz + r * math.sin(a)))
    return pts


def slab(bm, pts, y0, y1, bevel=0.0, segments=1):
    """A solid of an x-z outline between y0 (back) and y1 (front), its front edge rounded."""
    a = [bm.verts.new((x, y0, z)) for x, z in pts]
    b = [bm.verts.new((x, y1, z)) for x, z in pts]
    faces = [bm.faces.new((a[i - 1], a[i], b[i], b[i - 1])) for i in range(len(pts))]
    faces.append(bm.faces.new(list(reversed(a))))
    faces.append(bm.faces.new(b))
    if bevel:
        edges = list({e for f in faces for e in f.edges if all(abs(v.co.y - y1) < 1e-5 for v in e.verts)})
        bmesh.ops.bevel(bm, geom=edges, offset=bevel, segments=segments, profile=0.5, affect="EDGES",
                        clamp_overlap=True)
    return faces


def cylinder(bm, x, z, y0, y1, r, sides, bevel=0.0):
    """A round solid along y at (x, z), its front edge rounded."""
    return slab(bm, [(x + r * math.cos(2 * math.pi * k / sides), z + r * math.sin(2 * math.pi * k / sides))
                     for k in range(sides)], y0, y1, bevel, 2 if bevel else 1)


def finish(bm, obj_name, mat):
    me = bpy.data.meshes.new(obj_name)
    bm.to_mesh(me)
    bm.free()
    ob = bpy.data.objects.new(obj_name, me)
    bpy.context.collection.objects.link(ob)
    me.materials.append(mat)
    return ob


def cut(ob, cutter):
    m = ob.modifiers.new("cut", "BOOLEAN")
    m.operation, m.object, m.solver = "DIFFERENCE", cutter, "EXACT"
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=m.name)
    bpy.data.objects.remove(cutter)


steel = bpy.data.materials.new("steel")
glass = bpy.data.materials.new("glass")
brass = bpy.data.materials.new("brass")
light = bpy.data.materials.new("lockred")

# the escutcheon: a rounded plate, its front edge rounded over
bm = bmesh.new()
slab(bm, rounded_rect(X0, X1, Z0, Z1, 0.9, 5), 0.0, DEPTH, 0.14, 2)
plate = finish(bm, "plate", steel)
# the card slot: a raised housing across the plate with the slot cut through it
bm = bmesh.new()
slab(bm, rounded_rect(-0.95, 2.45, 3.92, 4.39, 0.2, 3), DEPTH - 0.05, DEPTH + 0.16, 0.05, 2)
housing = finish(bm, "housing", steel)
bm = bmesh.new()
slab(bm, rounded_rect(-0.76, 2.26, 4.1, 4.21, 0.05, 2), 0.18, DEPTH + 0.4)
cut(housing, finish(bm, "slot", steel))
# the reader's dark panel above the slot, set into the plate, and the light's bezel on it
bm = bmesh.new()
slab(bm, rounded_rect(-0.95, 2.45, 4.45, 5.85, 0.35, 4), DEPTH - 0.04, DEPTH + 0.03, 0.025, 1)
panel = finish(bm, "panel", glass)
bm = bmesh.new()
slab(bm, rounded_rect(-0.33, 1.78, 4.8, 5.27, 0.2, 4), DEPTH + 0.03, DEPTH + 0.08, 0.02, 1)
bezel = finish(bm, "bezel", steel)
# the light: the game's lockred, its UVs over the part of the texture the original's use
bm = bmesh.new()
slab(bm, rounded_rect(-0.24, 1.69, 4.86, 5.21, 0.16, 4), DEPTH + 0.06, DEPTH + 0.12, 0.03, 1)
led = finish(bm, "led", light)
uv = led.data.uv_layers.new()
for p in led.data.polygons:
    for li in p.loop_indices:
        co = led.data.vertices[led.data.loops[li].vertex_index].co
        uv.data[li].uv = (0.185 + 0.67 * (co.x + 0.24) / 1.93, 0.16 + 0.7 * (co.z - 4.86) / 0.35)

# the rose, its neck and the lever, turning about the hub
bm = bmesh.new()
cylinder(bm, HX, HZ, DEPTH - 0.05, 0.72, 0.95, 32, 0.12)
cylinder(bm, HX, HZ, 0.7, 1.95, 0.42, 20, 0.05)
cylinder(bm, HX, HZ, 1.85, 2.4, 0.62, 24, 0.12)
rose = finish(bm, "rose", steel)
# the lever: a rounded bar from the hub out along x, its end turned back to the door
W, T = 0.85, 0.46  # its height (z) and thickness (y)
prof = rounded_rect(-T / 2, T / 2, -W / 2, W / 2, 0.18, 3)  # (y, z) about the bar's middle
path = [(0.0, 2.35)] + [(0.0 + REACH * k / 8 * 0.86, 2.35 + 0.02 * k) for k in range(1, 9)]
path += [(REACH * 0.86 + 0.42 * math.sin(math.radians(a)), 2.51 - 0.42 * (1 - math.cos(math.radians(a))))
         for a in (30, 60, 90)]
bm = bmesh.new()
rings = []
for i, (d, y) in enumerate(path):
    a, b = Vector(path[max(i - 1, 0)]), Vector(path[min(i + 1, len(path) - 1)])
    t = (b - a).normalized()  # along the bar, in (d, y)
    n = Vector((-t.y, t.x))  # across it, in the door's direction
    ring = []
    for py, pz in prof:
        dd, yy = d + n.x * py, y + n.y * py
        ring.append(bm.verts.new((HX - dd, yy, HZ - 0.07 + pz)))
    rings.append(ring)
for r0, r1 in zip(rings, rings[1:]):
    for k in range(len(prof)):
        bm.faces.new((r0[k - 1], r0[k], r1[k], r1[k - 1]))
bm.faces.new(rings[0])
bm.faces.new(list(reversed(rings[-1])))
lever = finish(bm, "lever", steel)
# built pointing to -x for both models, so they share one UV layout and texture; lock_left's
# is mirrored about the hub once the texture is baked
lever.vertex_groups.new(name="lever").add(range(len(lever.data.vertices)), 1.0, "REPLACE")
# the key override cylinder below the lever, its keyway cut in
KZ = -1.55
bm = bmesh.new()
cylinder(bm, HX, KZ, DEPTH - 0.05, DEPTH + 0.2, 0.46, 24, 0.06)
cyl = finish(bm, "cylinder", brass)
bm = bmesh.new()
slab(bm, [(HX - 0.06, KZ - 0.26), (HX + 0.06, KZ - 0.26), (HX + 0.06, KZ + 0.12), (HX + 0.13, KZ + 0.2),
          (HX + 0.06, KZ + 0.28), (HX - 0.06, KZ + 0.28)], DEPTH + 0.05, DEPTH + 0.4)
cut(cyl, finish(bm, "keyway", brass))


# --- the texture, baked from procedural materials ---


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


def build(mat, dark, light_, grain):
    """Satin metal (or dark glass): brushed grain along x, grime in the hollows, the edges
    rubbed brighter."""
    mat.use_nodes = True
    nt = mat.node_tree
    nt.nodes.clear()
    out = node(nt, "ShaderNodeOutputMaterial")
    bsdf = node(nt, "ShaderNodeBsdfPrincipled")
    co = node(nt, "ShaderNodeTexCoord")
    sc = node(nt, "ShaderNodeMapping")
    sc.inputs["Scale"].default_value = (0.4, 40, 40)  # streaks along x: brushed
    nt.links.new(co.outputs["Object"], sc.inputs[0])
    br = node(nt, "ShaderNodeTexNoise")
    br.inputs["Scale"].default_value, br.inputs["Detail"].default_value = 3, 4
    nt.links.new(sc.outputs[0], br.inputs[0])
    col = mix(nt, ramp(nt, br.outputs["Fac"], 0.5 - grain, 0.5 + grain), dark, light_)
    blot = node(nt, "ShaderNodeTexNoise")
    blot.inputs["Scale"].default_value, blot.inputs["Detail"].default_value = 4, 6
    col = mix(nt, ramp(nt, blot.outputs["Fac"], 0.62, 0.85, (0, 0, 0, 1), (0.6, 0.6, 0.6, 1)), col, (0.035, 0.032, 0.03, 1))
    ao = node(nt, "ShaderNodeAmbientOcclusion", samples=16, only_local=True)
    ao.inputs["Distance"].default_value = 0.35
    col = mix(nt, ramp(nt, ao.outputs["AO"], 0.5, 0.95, (0.8, 0.8, 0.8, 1), (0, 0, 0, 1)), col, (0.03, 0.028, 0.025, 1))
    bev = node(nt, "ShaderNodeBevel", samples=8)
    bev.inputs["Radius"].default_value = 0.04
    geo = node(nt, "ShaderNodeNewGeometry")
    dot = node(nt, "ShaderNodeVectorMath", operation="DOT_PRODUCT")
    nt.links.new(bev.outputs[0], dot.inputs[0])
    nt.links.new(geo.outputs["Normal"], dot.inputs[1])
    col = mix(nt, ramp(nt, dot.outputs["Value"], 0.9, 0.99, (0.5, 0.5, 0.5, 1), (0, 0, 0, 1)), col,
              tuple(min(1, c * 1.35) for c in light_[:3]) + (1,))
    nt.links.new(col, bsdf.inputs["Base Color"])
    nt.links.new(bsdf.outputs[0], out.inputs["Surface"])
    return nt


build(steel, (0.05, 0.05, 0.052, 1), (0.11, 0.11, 0.115, 1), 0.2)
build(glass, (0.012, 0.013, 0.015, 1), (0.03, 0.032, 0.035, 1), 0.05)
build(brass, (0.33, 0.25, 0.12, 1), (0.5, 0.4, 0.2, 1), 0.15)

# the baked parts: one mesh, one UV map
baked = [plate, housing, panel, bezel, rose, lever, cyl]
bpy.ops.object.select_all(action="DESELECT")
for ob in baked:
    ob.select_set(True)
bpy.context.view_layer.objects.active = plate
bpy.ops.object.join()
obj = bpy.context.active_object
bpy.ops.object.mode_set(mode="EDIT")
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.mesh.quads_convert_to_tris(quad_method="BEAUTY", ngon_method="BEAUTY")
bpy.ops.uv.smart_project(angle_limit=math.radians(60), island_margin=0.004, area_weight=0.0)
bpy.ops.object.mode_set(mode="OBJECT")

scene = bpy.context.scene
scene.render.engine = "CYCLES"
scene.cycles.device = "GPU"
scene.cycles.samples = 64
scene.render.bake.margin = 8
scene.render.bake.use_pass_direct = scene.render.bake.use_pass_indirect = False
scene.render.bake.use_pass_color = True
img = bpy.data.images.new("lock", SIZE, SIZE, alpha=False)
for m in (steel, glass, brass):
    t = node(m.node_tree, "ShaderNodeTexImage", image=img)
    m.node_tree.nodes.active = t
if SIDE < 0:  # lock_left's layout is the same: lock's texture serves both
    bpy.ops.object.bake(type="DIFFUSE")
    os.makedirs(texdir, exist_ok=True)
    path = os.path.join(texdir, "lock-replace.png")
    img.filepath_raw, img.file_format = path, "PNG"
    img.save()
    print("wrote", path)

# all of it under the game's two materials, for tools/prop_pack.py
lock = bpy.data.materials.new("lock")
obj.data.materials.clear()
obj.data.materials.append(lock)
led.data.materials.clear()
led.data.materials.append(light)
lm = bmesh.new()
lm.from_mesh(led.data)
bmesh.ops.triangulate(lm, faces=lm.faces)
lm.to_mesh(led.data)
lm.free()
bpy.ops.object.select_all(action="DESELECT")
obj.select_set(True)
led.select_set(True)
bpy.context.view_layer.objects.active = obj
bpy.ops.object.join()
obj = bpy.context.active_object

# every closed piece turned outwards by its volume, then smooth shading with hard creases
bm = bmesh.new()
bm.from_mesh(obj.data)
if SIDE > 0:
    g = obj.vertex_groups["lever"].index
    deform = bm.verts.layers.deform.active
    for v in bm.verts:
        if g in v[deform]:
            v.co.x = 2 * HX - v.co.x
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
bm.to_mesh(obj.data)
bm.free()
for p in obj.data.polygons:
    p.use_smooth = True
obj.data.set_sharp_from_angle(angle=math.radians(35))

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
print(f"{name}: {len(obj.data.polygons)} triangles, {len(obj.data.vertices)} vertices")
print(dst)
