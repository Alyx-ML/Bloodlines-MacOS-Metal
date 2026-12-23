"""Shared steps of the Blender scripts that build a prop anew (prop_trashcan.py, ...): load the
extracted original (tools/mdl_extract.py) with one object per material to take UVs or paint
from, give new parts the original's UVs or bake the original's picture onto new UVs, and
write the remodel for tools/prop_pack.py.

    import prop_kit as kit
    ctx = kit.load()                      # reads the recipe named after "--"
    part = kit.mesh(bm, "rim", "trashcanside_clr")
    kit.transfer_uvs(part)                # nearest UVs of the original's faces of its material
    kit.bake(part, size=1024)             # or: new UVs, the original's picture baked onto them
    kit.finish([part, ...])               # join, export in the game's winding, print the counts

Each part carries one material, named as the game's. Parts are wound as Blender expects
(counter-clockwise seen from outside); finish() turns closed pieces outward by their volume
when asked (orient=True) and writes the OBJ clockwise, as the extracted model has it.
"""
import json
import math
import os
import re
import sys

import bmesh
import bpy
from mathutils import Vector

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
ctx = None


class Ctx:
    pass


def load():
    """The recipe, the original and its materials split apart."""
    global ctx
    ctx = Ctx()
    ctx.recipe = json.load(open(sys.argv[sys.argv.index("--") + 1]))
    ctx.rel = os.path.splitext(ctx.recipe["model"])[0][len("models/"):]
    ctx.name = os.path.basename(ctx.rel)
    base = os.path.join(ROOT, "build", "props", ctx.rel, ctx.name)
    ctx.dst = base + "_remodel.obj"
    ctx.texdir = os.path.join(ROOT, "build", "textures", "maps", "all", "models", os.path.dirname(ctx.rel))
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.wm.obj_import(filepath=base + ".obj", forward_axis="Y", up_axis="Z")
    orig = bpy.context.selected_objects[0]
    ctx.orig_tris = len(orig.data.polygons)
    for m in orig.data.materials:  # kept apart from the new materials' names
        m.name = "src_" + m.name
    ctx.sources = {}
    for i, m in enumerate(orig.data.materials):
        ob = orig.copy()
        ob.data = orig.data.copy()
        bpy.context.collection.objects.link(ob)
        bm = bmesh.new()
        bm.from_mesh(ob.data)
        bmesh.ops.delete(bm, geom=[f for f in bm.faces if f.material_index != i], context="FACES")
        bm.to_mesh(ob.data)
        bm.free()
        ob.hide_set(True)
        ctx.sources[m.name[4:]] = ob
    ctx.orig = orig
    orig.hide_set(True)
    ctx.materials = {}
    return ctx


def material(name):
    if name not in ctx.materials:
        ctx.materials[name] = bpy.data.materials.new(name)
    return ctx.materials[name]


def mesh(bm, label, mat):
    """A part from a bmesh, all of it in one material."""
    me = bpy.data.meshes.new(label)
    bm.to_mesh(me)
    bm.free()
    ob = bpy.data.objects.new(label, me)
    bpy.context.collection.objects.link(ob)
    me.materials.append(material(mat))
    if not me.uv_layers:
        me.uv_layers.new(name="UVMap")
    return ob


def transfer_uvs(ob, source=None):
    """Each corner takes the UV of the nearest point of the original's faces of the material."""
    src = ctx.sources[source or ob.data.materials[0].name]
    src.hide_set(False)  # a hidden source gives nothing
    dt = ob.modifiers.new("uv", "DATA_TRANSFER")
    dt.object = src
    dt.use_loop_data, dt.data_types_loops, dt.loop_mapping = True, {"UV"}, "POLYINTERP_NEAREST"
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.modifier_apply(modifier=dt.name)
    src.hide_set(True)


class Planes:
    """The original's triangles of one material with their outward normals and their own
    mappings (each triangle's UVs carried across its plane), to map new faces as it does.
    only(points, uvs) keeps some of them (one part's, or one region of the texture's)."""

    def __init__(self, mat, only=None):
        me = ctx.sources[mat].data
        uv = me.uv_layers.active.data
        self.tris = []
        for p in me.polygons:
            idx = list(p.loop_indices)
            for k in range(1, len(idx) - 1):
                ls = (idx[0], idx[k], idx[k + 1])
                pts = [me.vertices[me.loops[i].vertex_index].co.copy() for i in ls]
                n = (pts[1] - pts[0]).cross(pts[2] - pts[0])
                if n.length < 1e-9:
                    continue
                uvs = [uv[i].uv.copy() for i in ls]
                if only and not only(pts, uvs):
                    continue
                uv_area = abs((uvs[1] - uvs[0]).cross(uvs[2] - uvs[0]))
                # the extracted model is wound clockwise, so its outward normal is the reverse
                self.tris.append((pts, uvs, -n.normalized(), uv_area / n.length))
        assert self.tris, f"no triangles of {mat} kept"
        # triangles drawn with far fewer texels than the rest (thin walls given a few rows of the
        # picture) are not carried across to wider faces; a strip squeezed one way only shows
        # in its area, so the bar is set high
        dens = sorted(t[3] for t in self.tris)
        floor = dens[len(dens) // 2] * 0.4
        self.tris = [(pts, uvs, n, d >= floor) for pts, uvs, n, d in self.tris]

    def nearest(self, centre, normal, min_dot=0.5):
        """The triangle facing within 60 degrees of normal nearest to centre; failing that the
        nearest facing any way (its mapping is then turned to the face, see plane_uvs)."""
        for test in (lambda t: t[2].dot(normal) >= min_dot and t[3],
                     lambda t: t[2].dot(normal) >= min_dot,
                     lambda t: t[3],
                     lambda t: True):
            best = None
            for t in self.tris:
                if test(t):
                    d = closest_on_triangle(centre, t[0])
                    if best is None or d < best[0]:
                        best = (d, t)
            if best:
                return best[1]

    @staticmethod
    def uv_at(tri, q):
        """q's UV in the triangle's mapping, extended across its whole plane."""
        (a, b, c), (ua, ub, uc), n, _ = tri
        e1, e2 = b - a, c - a
        d = q - a
        g11, g12, g22 = e1.dot(e1), e1.dot(e2), e2.dot(e2)
        det = g11 * g22 - g12 * g12
        r1, r2 = d.dot(e1), d.dot(e2)
        s = (g22 * r1 - g12 * r2) / det
        t = (g11 * r2 - g12 * r1) / det
        return ua + s * (ub - ua) + t * (uc - ua)


def closest_on_triangle(p, tri):
    from mathutils.geometry import closest_point_on_tri
    return (closest_point_on_tri(p, *tri) - p).length


def plane_uvs(ob, source=None, pick=None, only=None, planes=None):
    """Each face takes the mapping of the original's triangle facing its way that lies nearest
    (or pick(face centre, normal) gives the point and direction to look from), carried across
    that triangle's plane, so a face set out from an original one keeps its picture unstretched.
    A face turned from its triangle (a chamfer, a plate's top over a post's sides) has the
    mapping turned with it about its middle, so it is not smeared either. only: as Planes'."""
    planes = planes or Planes(source or ob.data.materials[0].name, only)
    me = ob.data
    uv = me.uv_layers.active.data
    for p in me.polygons:
        c, n = p.center.copy(), p.normal.copy()
        if pick:
            c, n = pick(c, n)
        tri = planes.nearest(c, n)
        turn = p.normal.rotation_difference(tri[2]) if p.normal.length > 0.5 else None
        for i in p.loop_indices:
            q = me.vertices[me.loops[i].vertex_index].co
            if turn is not None:
                q = p.center + turn @ (q - p.center)
            uv[i].uv = Planes.uv_at(tri, q)
    return planes


def bake(ob, size=1024, reach=8.0, extrusion=1.5, angle=50, picture=None):
    """New UVs for the part, and the original's picture of its material baked onto them
    (Cycles, selected to active), written as <texture>-replace.png for tools/tex_pack.py.
    picture: a sharper copy of the original's texture (an upscale, same layout) to bake from."""
    mat = ob.data.materials[0]
    bpy.ops.object.select_all(action="DESELECT")
    ob.select_set(True)
    bpy.context.view_layer.objects.active = ob
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.uv.smart_project(angle_limit=math.radians(angle), island_margin=0.004, area_weight=0.0)
    bpy.ops.object.mode_set(mode="OBJECT")
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "GPU"
    scene.cycles.samples = 4
    b = scene.render.bake
    b.margin, b.use_selected_to_active, b.cage_extrusion, b.max_ray_distance = 8, True, extrusion, reach
    b.use_pass_direct = b.use_pass_indirect = False
    b.use_pass_color = True
    img = bpy.data.images.new(mat.name, size, size, alpha=False)
    mat.use_nodes = True
    tex = mat.node_tree.nodes.new("ShaderNodeTexImage")
    tex.image = img
    mat.node_tree.nodes.active = tex
    src = ctx.sources[mat.name]
    if picture:
        sharp = bpy.data.images.load(picture)
        for n in src.data.materials[0].node_tree.nodes:
            if n.type == "TEX_IMAGE":
                n.image = sharp
    src.hide_set(False)
    src.select_set(True)
    bpy.ops.object.bake(type="DIFFUSE")
    src.hide_set(True)
    os.makedirs(ctx.texdir, exist_ok=True)
    path = os.path.join(ctx.texdir, mat.name + "-replace.png")
    img.filepath_raw, img.file_format = path, "PNG"
    img.save()
    print("wrote", path)


def finish(parts, orient=False, sharp=35):
    """Join the parts and write the remodel in the game's winding, with the counts."""
    for ob in ctx.sources.values():
        bpy.data.objects.remove(ob)
    bpy.data.objects.remove(ctx.orig)
    if os.environ.get("PROP_PARTS"):  # where the triangles go, by part
        tally = {}
        for ob in parts:
            label = ob.name.split(".")[0]
            tally[label] = tally.get(label, 0) + sum(len(p.vertices) - 2 for p in ob.data.polygons)
        print("parts:", sorted(tally.items(), key=lambda kv: -kv[1]))
    bpy.ops.object.select_all(action="DESELECT")
    for ob in parts:
        ob.data.uv_layers[0].name = "UVMap"  # joined by name; bmesh names its own differently
        ob.select_set(True)
    bpy.context.view_layer.objects.active = parts[0]
    bpy.ops.object.join()
    out = bpy.context.active_object
    bm = bmesh.new()
    bm.from_mesh(out.data)
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=0.001)
    # faces lying in one plane with one unbroken mapping merged, and points along straight
    # edges dropped, before cutting into triangles: the shape and the picture stay as they are
    bmesh.ops.dissolve_limit(bm, angle_limit=math.radians(0.5), use_dissolve_boundaries=False,
                             verts=list(bm.verts), edges=list(bm.edges), delimit={"MATERIAL", "UV"})
    bmesh.ops.triangulate(bm, faces=bm.faces)
    if orient:  # every closed piece turned outwards by its volume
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
    for p in out.data.polygons:
        p.use_smooth = True
    out.data.set_sharp_from_angle(angle=math.radians(sharp))
    counts = {m.name: sum(p.material_index == i for p in out.data.polygons)
              for i, m in enumerate(out.data.materials)}
    bpy.ops.object.select_all(action="DESELECT")
    out.select_set(True)
    bpy.ops.wm.obj_export(filepath=ctx.dst, export_selected_objects=True, forward_axis="Y", up_axis="Z",
                          export_triangulated_mesh=True, export_normals=True, export_uv=True,
                          export_materials=True, path_mode="STRIP")
    # the game's winding (clockwise), the normals still outward, as the extracted model has them
    text = open(ctx.dst).read()
    text = re.sub(r"^f (.*)$", lambda m: "f " + " ".join(reversed(m.group(1).split())), text, flags=re.M)
    text = re.sub(r"^mtllib .*$", "mtllib " + ctx.name + ".mtl", text, flags=re.M)
    open(ctx.dst, "w").write(text)
    print(f"{ctx.name}: {ctx.orig_tris} triangles -> {len(out.data.polygons)} triangles, "
          f"{len(out.data.vertices)} vertices", counts)
    print(ctx.dst)


def revolve(bm, profile, sides, uv=None, a0=0.0):
    """A surface of revolution about z from (radius, z) points, bottom to top, faces outward
    when the profile runs upward on the outside (reverse the profile for an inside). uv(angle
    in degrees, profile index) gives each corner's UV, or the part takes them later."""
    rings = [[bm.verts.new((r * math.cos(math.radians(a0 + 360 * j / sides)),
                            r * math.sin(math.radians(a0 + 360 * j / sides)), z)) if r > 1e-6 else None
              for j in range(sides)] for r, z in profile]
    centres = {}
    faces = []
    for i in range(len(profile) - 1):
        for j in range(sides):
            k = (j + 1) % sides
            a, b, c, d = rings[i][j], rings[i][k], rings[i + 1][k], rings[i + 1][j]
            if a is None:
                a = b = centres.setdefault(i, bm.verts.new((0, 0, profile[i][1])))
                quad = (a, c, d)
            elif d is None:
                c = d = centres.setdefault(i + 1, bm.verts.new((0, 0, profile[i + 1][1])))
                quad = (a, b, d)
            else:
                quad = (a, b, c, d)
            f = bm.faces.new(quad)
            faces.append((f, i, j))
    if uv:
        layer = bm.loops.layers.uv.verify()
        for f, i, j in faces:
            for loop in f.loops:
                co = loop.vert.co
                ang = math.degrees(math.atan2(co.y, co.x)) - a0
                # the corner's own column (the seam's last column at 360, not 0)
                col = j if abs(((ang - 360 * j / sides) + 180) % 360 - 180) < 180 / sides else j + 1
                rho = math.hypot(co.x, co.y)  # the nearer ring, flat rings told apart by radius
                row = i if (math.hypot(rho - profile[i][0], co.z - profile[i][1])
                            < math.hypot(rho - profile[i + 1][0], co.z - profile[i + 1][1])) else i + 1
                loop[layer].uv = uv(360 * col / sides, row)
    return faces


def along(piece):
    """v along an original profile piece, from its (radius, z, v) corners: a point takes the v
    of the nearest point of the piece, interpolated along the segment it falls on."""
    def v_at(r, z):
        best = None
        for (r0, z0, v0), (r1, z1, v1) in zip(piece, piece[1:]):
            dr, dz = r1 - r0, z1 - z0
            t = max(0.0, min(1.0, ((r - r0) * dr + (z - z0) * dz) / (dr * dr + dz * dz)))
            d = math.hypot(r0 + t * dr - r, z0 + t * dz - z)
            if best is None or d < best[0]:
                best = (d, v0 + t * (v1 - v0))
        return best[1]
    return v_at


def chaikin(points, times=2):
    """A polyline rounded by corner cutting, its ends kept."""
    for _ in range(times):
        out = [points[0]]
        for p, q in zip(points, points[1:]):
            out += [tuple(0.75 * a + 0.25 * b for a, b in zip(p, q)), tuple(0.25 * a + 0.75 * b for a, b in zip(p, q))]
        out.append(points[-1])
        points = out
    return points
