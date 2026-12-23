"""Builds a map's level in the Unreal Engine 5 project from what tests/ue_export and
tools/ue_export_props.py wrote (unreal/README.md). Run by unreal/setup.sh inside Unreal's
editor, without a window:

    BL_UE_EXPORT=<export dir> BL_UE_MAP=<map> UnrealEditor-Cmd BloodlinesUE.uproject -run=pythonscript -script=build_level.py

(the folders are given in the environment: Unreal splits the script's arguments at spaces).

Imports every texture once, makes a material instance per game material (M_SurfacePBR: the
port's colour texture, its normal and roughness maps where it has them, how metallic,
glowing ones lit from within, alpha-tested and see-through ones masked and two-sided), imports the world's cells and each prop model, places them, adds the
map's lights as the lighting rebake gives them off (lm_bake.m bake_light: steady point and
spot lights only, lamps with a fixture 1.5 times stronger from their globe; the level
designers' blue fills too, without shadows, standing in for the light that Lumen's medium
quality bounces too little of), the decals and the sky, then saves the level as /Game/Maps/<map>. Lights with a light style
(flickering or switched) are tagged bl_style_<n>, and props the game moves or changes
(everything but the map's static props) bl_dynamic: in play the plugin scales the first by
the style each frame and hides the second, whose models come from the game posed
(tools/ue_models.py, imported at /Game/Models). The brush entities (doors, lifts) are placed
where they stand, tagged bl_brush_<model>, for the plugin to move as the game does.
Run again, it replaces only what it placed (MINE): what was added by hand stays. While
the project is open, setup.sh runs it in that editor instead (through unreal/remote.py),
which leaves the level's changes unsaved for whoever is working in it.

Light units: the game's light reaching a surface d units away is its intensity over
(constant + linear d + quadratic d^2), 1 being a white surface drawn at full white. Here a
point light gives (candelas / metres^2) lux and a white surface under E lux is drawn at
E / pi / 1.2 with the fixed exposure (EV 0) the level uses, so a light's candelas are matched
to the game's light at REF units away: 1.2 pi times it, times REF in metres squared.
"""
import hashlib
import json
import math
import os
import re
import struct
import time
import zlib

import unreal

REF = 100.0      # game units at which a light's strength is matched
LAMP = 1.5       # lm_bake.m BAKE_LAMP
REACH = 2.0      # lm_bake.m BAKE_REACH
GLOW = 8.0       # what glows: its texture times this, lit from within
MINE = ("World", "Props", "Lights", "Decals")  # the outliner folders this script places in
TRIM = [((475.192, -1798.0, 86.3523), 0.3), ((-153.998, 303.213, 86.3523), 0.3)]  # lm_bake.m lamp_trim (sm_hub_1)

tools = unreal.AssetToolsHelpers.get_asset_tools()
mel = unreal.MaterialEditingLibrary
eal = unreal.EditorAssetLibrary
started = time.time()
IMPORTED = os.path.join(unreal.Paths.convert_relative_path_to_full(unreal.Paths.project_saved_dir()), "bl_imported.json")
IN_EDITOR = "-run=" not in unreal.SystemLibrary.get_command_line().lower()


def log(msg):
    unreal.log_warning("[bl] %s (%.0f s)" % (msg, time.time() - started))


def file_sum(f):
    """The MD5 of a file's contents, with a glTF's the .bin beside it (where its data is)."""
    h = hashlib.md5(open(f, "rb").read())
    if f.endswith(".gltf") and os.path.exists(f[:-5] + ".bin"):
        h.update(open(f[:-5] + ".bin", "rb").read())
    return h.hexdigest()


def import_files(files, dest):
    """Imports files (absolute paths) into the content folder dest; returns path -> asset.
    A file already imported there with the same contents (IMPORTED, by its hash) is not
    imported again: its asset is loaded."""
    done = json.load(open(IMPORTED)) if os.path.exists(IMPORTED) else {}
    out, todo, sums = {}, [], {}
    for f in files:
        sums[f] = file_sum(f)
        path = "%s/%s" % (dest, os.path.splitext(os.path.basename(f))[0])
        if done.get(f) == sums[f] and eal.does_asset_exist(path):
            out[f] = [unreal.load_asset(path)]
        else:
            todo.append(f)
    # In batches, each noted as done once imported, so a stopped build picks up where it was.
    for at in range(0, len(todo), 100):
        batch, tasks = todo[at:at + 100], []
        for f in batch:
            t = unreal.AssetImportTask()
            t.filename = f
            t.destination_path = dest
            t.automated = True
            t.replace_existing = True
            t.save = not IN_EDITOR
            tasks.append(t)
        tools.import_asset_tasks(tasks)
        for f, t in zip(batch, tasks):
            out[f] = [unreal.load_asset(p) for p in t.imported_object_paths]
            if out[f]:
                done[f] = sums[f]
        json.dump(done, open(IMPORTED, "w"), indent=0)
        log("imported %d of %d new files into %s" % (min(at + 100, len(todo)), len(todo), dest))
    return out


def white_linear():
    """A small white texture stored as linear masks: the roughness map's stand-in."""
    path = "/Game/Textures/Defaults/T_WhiteLinear"
    if eal.does_asset_exist(path):
        return unreal.load_asset(path)
    png = os.path.join(unreal.Paths.convert_relative_path_to_full(unreal.Paths.project_saved_dir()), "T_WhiteLinear.png")
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    with open(png, "wb") as f:  # 4x4 white, 8-bit RGB
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0)) +
                chunk(b"IDAT", zlib.compress(b"".join(b"\0" + b"\xff" * 12 for _ in range(4)))) + chunk(b"IEND", b""))
    t = import_files([png], "/Game/Textures/Defaults")[png][0]
    t.set_editor_property("srgb", False)
    t.set_editor_property("compression_settings", unreal.TextureCompressionSettings.TC_MASKS)
    eal.save_loaded_asset(t)
    return t


def master(name, masked):
    path = "/Game/Materials/" + name
    if eal.does_asset_exist(path):
        m = unreal.load_asset(path)
        if not m.get_editor_property("used_with_skeletal_mesh"):  # made before people were drawn
            m.set_editor_property("used_with_skeletal_mesh", True)
            mel.recompile_material(m)
            eal.save_loaded_asset(m)
        return m
    m = tools.create_asset(name, "/Game/Materials", unreal.Material, unreal.MaterialFactoryNew())
    tex = mel.create_material_expression(m, unreal.MaterialExpressionTextureSampleParameter2D, -800, 0)
    tex.set_editor_property("parameter_name", "Base")
    tex.set_editor_property("texture", unreal.load_asset("/Engine/EngineResources/DefaultTexture"))
    mel.connect_material_property(tex, "RGB", unreal.MaterialProperty.MP_BASE_COLOR)
    nrm = mel.create_material_expression(m, unreal.MaterialExpressionTextureSampleParameter2D, -800, -300)
    nrm.set_editor_property("parameter_name", "Normal")
    nrm.set_editor_property("sampler_type", unreal.MaterialSamplerType.SAMPLERTYPE_NORMAL)
    nrm.set_editor_property("texture", unreal.load_asset("/Engine/EngineMaterials/DefaultNormal"))
    mel.connect_material_property(nrm, "RGB", unreal.MaterialProperty.MP_NORMAL)
    # Roughness: the map where there is one (HasRough 1), else a plain 0.8.
    rmap = mel.create_material_expression(m, unreal.MaterialExpressionTextureSampleParameter2D, -800, 600)
    rmap.set_editor_property("parameter_name", "Rough")
    rmap.set_editor_property("sampler_type", unreal.MaterialSamplerType.SAMPLERTYPE_MASKS)
    rmap.set_editor_property("texture", white_linear())
    has_rough = mel.create_material_expression(m, unreal.MaterialExpressionScalarParameter, -600, 800)
    has_rough.set_editor_property("parameter_name", "HasRough")
    plain = mel.create_material_expression(m, unreal.MaterialExpressionConstant, -600, 700)
    plain.set_editor_property("r", 0.8)
    rlerp = mel.create_material_expression(m, unreal.MaterialExpressionLinearInterpolate, -300, 650)
    mel.connect_material_expressions(plain, "", rlerp, "A")
    mel.connect_material_expressions(rmap, "R", rlerp, "B")
    mel.connect_material_expressions(has_rough, "", rlerp, "Alpha")
    mel.connect_material_property(rlerp, "", unreal.MaterialProperty.MP_ROUGHNESS)
    metal = mel.create_material_expression(m, unreal.MaterialExpressionScalarParameter, -300, 900)
    metal.set_editor_property("parameter_name", "Metal")
    mel.connect_material_property(metal, "", unreal.MaterialProperty.MP_METALLIC)
    glow = mel.create_material_expression(m, unreal.MaterialExpressionScalarParameter, -800, 300)
    glow.set_editor_property("parameter_name", "Glow")
    by_alpha = mel.create_material_expression(m, unreal.MaterialExpressionScalarParameter, -800, 400)
    by_alpha.set_editor_property("parameter_name", "GlowByAlpha")
    one = mel.create_material_expression(m, unreal.MaterialExpressionConstant, -600, 500)
    one.set_editor_property("r", 1.0)
    lerp = mel.create_material_expression(m, unreal.MaterialExpressionLinearInterpolate, -400, 400)
    mel.connect_material_expressions(one, "", lerp, "A")
    mel.connect_material_expressions(tex, "A", lerp, "B")
    mel.connect_material_expressions(by_alpha, "", lerp, "Alpha")
    m1 = mel.create_material_expression(m, unreal.MaterialExpressionMultiply, -400, 200)
    mel.connect_material_expressions(tex, "RGB", m1, "A")
    mel.connect_material_expressions(glow, "", m1, "B")
    m2 = mel.create_material_expression(m, unreal.MaterialExpressionMultiply, -200, 250)
    mel.connect_material_expressions(m1, "", m2, "A")
    mel.connect_material_expressions(lerp, "", m2, "B")
    mel.connect_material_property(m2, "", unreal.MaterialProperty.MP_EMISSIVE_COLOR)
    # Also on the people the game poses (without it Unreal draws them with its default grid).
    m.set_editor_property("used_with_skeletal_mesh", True)
    if masked:
        m.set_editor_property("blend_mode", unreal.BlendMode.BLEND_MASKED)
        m.set_editor_property("two_sided", True)
        mel.connect_material_property(tex, "A", unreal.MaterialProperty.MP_OPACITY_MASK)
    mel.recompile_material(m)
    return m


def sky_material():
    name = "M_Sky"
    path = "/Game/Materials/" + name
    if eal.does_asset_exist(path):
        return unreal.load_asset(path)
    m = tools.create_asset(name, "/Game/Materials", unreal.Material, unreal.MaterialFactoryNew())
    m.set_editor_property("shading_model", unreal.MaterialShadingModel.MSM_UNLIT)
    m.set_editor_property("is_sky", True)
    tex = mel.create_material_expression(m, unreal.MaterialExpressionTextureSampleParameter2D, -600, 0)
    tex.set_editor_property("parameter_name", "Base")
    tex.set_editor_property("texture", unreal.load_asset("/Engine/EngineResources/DefaultTexture"))
    mel.connect_material_property(tex, "RGB", unreal.MaterialProperty.MP_EMISSIVE_COLOR)
    mel.recompile_material(m)
    return m


def decal_material():
    """Decals: the texture's colour where its alpha says, over what is under it."""
    name = "M_Decal"
    path = "/Game/Materials/" + name
    if eal.does_asset_exist(path):
        return unreal.load_asset(path)
    m = tools.create_asset(name, "/Game/Materials", unreal.Material, unreal.MaterialFactoryNew())
    m.set_editor_property("material_domain", unreal.MaterialDomain.MD_DEFERRED_DECAL)
    m.set_editor_property("blend_mode", unreal.BlendMode.BLEND_TRANSLUCENT)
    tex = mel.create_material_expression(m, unreal.MaterialExpressionTextureSampleParameter2D, -600, 0)
    tex.set_editor_property("parameter_name", "Base")
    tex.set_editor_property("texture", unreal.load_asset("/Engine/EngineResources/DefaultTexture"))
    mel.connect_material_property(tex, "RGB", unreal.MaterialProperty.MP_BASE_COLOR)
    mel.connect_material_property(tex, "A", unreal.MaterialProperty.MP_OPACITY)
    rough = mel.create_material_expression(m, unreal.MaterialExpressionConstant, -400, 300)
    rough.set_editor_property("r", 0.8)
    mel.connect_material_property(rough, "", unreal.MaterialProperty.MP_ROUGHNESS)
    mel.recompile_material(m)
    return m


def instance(name, parent, tex, glow, by_alpha, normal=None, rough=None, metal=0.0):
    """The material instance name, made or brought up to date (only what differs is set: each
    change has the editor update it)."""
    path = "/Game/Materials/Instances/" + name
    if eal.does_asset_exist(path):
        mi = unreal.load_asset(path)
    else:
        mi = tools.create_asset(name, "/Game/Materials/Instances", unreal.MaterialInstanceConstant,
                                unreal.MaterialInstanceConstantFactoryNew())
    if mi.get_editor_property("parent") != parent:
        mel.set_material_instance_parent(mi, parent)
    if tex and mel.get_material_instance_texture_parameter_value(mi, "Base") != tex:
        mel.set_material_instance_texture_parameter_value(mi, "Base", tex)
    for p, t in (("Normal", normal or unreal.load_asset("/Engine/EngineMaterials/DefaultNormal")),
                 ("Rough", rough or white_linear())):
        if parent.get_name().startswith("M_SurfacePBR") and mel.get_material_instance_texture_parameter_value(mi, p) != t:
            mel.set_material_instance_texture_parameter_value(mi, p, t)
    scalars = [("Glow", glow), ("GlowByAlpha", by_alpha)]
    if parent.get_name().startswith("M_SurfacePBR"):
        scalars += [("HasRough", 1.0 if rough else 0.0), ("Metal", metal)]
    for p, v in scalars:
        if mel.get_material_instance_scalar_parameter_value(mi, p) != v:
            mel.set_material_instance_scalar_parameter_value(mi, p, v)
    return mi


def first_mesh(objs):
    for o in objs:
        if isinstance(o, unreal.StaticMesh):
            return o
    return None


def assign(mesh, mats):
    """Gives each of mesh's material slots (named as the OBJ's usemtl) its instance."""
    for i, s in enumerate(mesh.static_materials):
        mi = mats.get(str(s.material_slot_name))
        if mi:
            mesh.set_material(i, mi)


def place(mesh, loc, rot):
    """A static mesh actor showing mesh (spawning from the mesh itself places nothing without a window)."""
    a = unreal.get_editor_subsystem(unreal.EditorActorSubsystem).spawn_actor_from_class(unreal.StaticMeshActor, loc, rot)
    a.static_mesh_component.set_static_mesh(mesh)
    a.set_actor_label(mesh.get_name())
    return a


def light_strength(l):
    """The light's candelas and reach (cm) as the rebake gives it off; None: left out."""
    if l["type"] not in (1, 2):
        return None
    i = l["intensity"]
    r, b, m = i[0], i[2], max(i)
    if l["fixture"]:
        k = LAMP
        for o, t in TRIM:
            if all(abs(l["game_pos"][c] - o[c]) < 1 for c in range(3)):
                k *= t
    else:
        k = 1.0
    c0, c1, c2 = l["att"]
    if c0 <= 0 and c1 <= 0 and c2 <= 0:
        c2 = 1.0
    e_ref = 1.0 / (c0 + c1 * REF + c2 * REF * REF)
    cd = [x * k * e_ref * 1.2 * math.pi * (REF * 0.0254) ** 2 for x in i]
    if l["radius"] > 0:
        reach = l["radius"] * REACH
    else:  # where it falls to 1/500 of white
        reach = REF
        while reach < 4000 and m * k / (c0 + c1 * reach + c2 * reach * reach) > 0.002:
            reach *= 1.25
    return cd, reach * 2.54


def main():
    export, mapname = os.environ["BL_UE_EXPORT"], os.environ["BL_UE_MAP"]
    j = lambda n: json.load(open(os.path.join(export, n)))
    world, prop_mats, props, sky, lights = (j("world_materials.json"), j("prop_materials.json"), j("props.json"),
                                            j("sky.json"), j("lights.json"))
    decals = j("decals_placed.json")
    # The models the game draws in play (tools/ue_models.py), posed by the plugin each frame.
    has_models = os.path.exists(os.path.join(export, "models.json"))
    play_models, model_mats = (j("models.json"), j("model_materials.json")) if has_models else ([], [])
    # Textures, once each.
    pngs = sorted({m.get(k) for m in world + prop_mats + model_mats + decals["materials"] for k in ("png", "normal", "rough")
                   if m.get(k)} | {v for v in sky["faces"].values() if v})
    tex = {}
    imported = import_files([os.path.join(export, p) for p in pngs], "/Game/Textures/" + mapname)
    for p in pngs:
        objs = imported.get(os.path.join(export, p)) or []
        tex[p] = next((o for o in objs if isinstance(o, unreal.Texture)), None)
    # The port's normal and roughness maps are data, not colour.
    kinds = {m[k]: k for m in world + prop_mats + model_mats for k in ("normal", "rough") if m.get(k)}
    for p, k in kinds.items():
        t = tex.get(p)
        if not t:
            continue
        want = unreal.TextureCompressionSettings.TC_NORMALMAP if k == "normal" else unreal.TextureCompressionSettings.TC_MASKS
        if t.get_editor_property("compression_settings") != want or t.get_editor_property("srgb"):
            t.set_editor_property("srgb", False)
            t.set_editor_property("compression_settings", want)
    log("%d textures imported (%d normal and roughness maps)" % (sum(1 for t in tex.values() if t), len(kinds)))
    surf, surf_masked = master("M_SurfacePBR", False), master("M_SurfacePBRMasked", True)
    mats = {}
    for m in world + prop_mats + model_mats:
        parent = surf_masked if m["see_through"] else surf
        glow = GLOW if m["glow"] else 0.0
        mats[m["slot"]] = instance("MI_" + m["slot"], parent, tex.get(m["png"]), glow, 1.0 if m["glow"] == 2 else 0.0,
                                   tex.get(m.get("normal")), tex.get(m.get("rough")), m.get("metal", 0.0))
    mdecal = decal_material()
    dmats = {m["slot"]: (instance("MI_" + m["slot"], mdecal, tex.get(m["png"]), 0.0, 0.0), m["size"])
             for m in decals["materials"]}
    log("%d material instances" % (len(mats) + len(dmats)))
    # The world's cells and the prop models.
    cells = sorted(f for f in os.listdir(export) if f.startswith("world_") and f.endswith(".obj"))
    got = import_files([os.path.join(export, f) for f in cells], "/Game/Meshes/%s/World" % mapname)
    world_meshes = []
    for f in cells:
        mesh = first_mesh(got[os.path.join(export, f)])
        if mesh:
            assign(mesh, mats)
            world_meshes.append(mesh)
    models = sorted({p["model"] for p in props})
    got = import_files([os.path.join(export, "props", m + ".obj") for m in models], "/Game/Meshes/%s/Props" % mapname)
    prop_meshes = {}
    for m in models:
        mesh = first_mesh(got[os.path.join(export, "props", m + ".obj")])
        if mesh:
            assign(mesh, mats)
            prop_meshes[m] = mesh
    # The brush entities (doors, lifts, windows), each in its own space: placed where it stands,
    # moved in play as the game moves it.
    brushes = j("brushes.json") if os.path.exists(os.path.join(export, "brushes.json")) else []
    bfiles = [os.path.join(export, "brush_%d.obj" % b["model"]) for b in brushes]
    got = import_files(bfiles, "/Game/Meshes/%s/Brushes" % mapname)
    brush_meshes = []
    for b, f in zip(brushes, bfiles):
        mesh = first_mesh(got.get(f) or [])
        if mesh:
            assign(mesh, mats)
            brush_meshes.append((b, mesh))
    log("%d world cells, %d brush entities, %d of %d prop models imported" %
        (len(world_meshes), len(brush_meshes), len(prop_meshes), len(models)))
    if play_models:
        import_models(export, play_models, mats)
    # The level.
    les = unreal.get_editor_subsystem(unreal.LevelEditorSubsystem)
    eas = unreal.get_editor_subsystem(unreal.EditorActorSubsystem)
    level = "/Game/Maps/" + mapname
    # An existing level is kept with everything added to it by hand (the sky and weather, its
    # post process): only what this script places (the folders MINE) is taken out and placed
    # again. Without a window the editor has no world to place actors in until a level asset
    # is opened (new_level makes none), so a new level is made as an asset, saved, then opened.
    if not eal.does_asset_exist(level):
        tools.create_asset(mapname, "/Game/Maps", unreal.World, unreal.WorldFactory())
        eal.save_asset(level, only_if_is_dirty=False)
    if not unreal.EditorLevelLibrary.get_editor_world().get_path_name().startswith(level + "."):
        unreal.EditorLoadingAndSavingUtils.load_map(level)
    actors = eas.get_all_level_actors()
    hand_sky = any(a.get_class().get_name().startswith("Ultra_Dynamic_Sky") for a in actors)
    mine = [a for a in actors if str(a.get_folder_path()).split("/")[0] in MINE + (("Sky",) if hand_sky else ())]
    for a in mine:
        eas.destroy_actor(a)
    if not eas.get_all_level_actors() and \
            not eas.spawn_actor_from_class(unreal.Note, unreal.Vector(0, 0, 0), unreal.Rotator(0, 0, 0)):
        raise RuntimeError("no world to place actors in")
    actors = eas.get_all_level_actors()
    for mesh in world_meshes:
        a = place(mesh, unreal.Vector(0, 0, 0), unreal.Rotator(0, 0, 0))
        a.set_folder_path("World")
    for b, mesh in brush_meshes:
        a = place(mesh, unreal.Vector(*b["pos"]), unreal.Rotator(0, 0, 0))
        a.static_mesh_component.set_mobility(unreal.ComponentMobility.MOVABLE)
        a.set_actor_label("%s_%d" % (b["class"] or "brush", b["model"]))
        a.tags = ["bl_brush_%d" % b["model"]]
        a.set_folder_path("World/Brushes")
    # A lamp's own fitting casts no shadow: its light starts at the bulb inside it, which the
    # globe and hood would otherwise close in (the game's lamps are never shadowed by them).
    bulbs = [l["bulb"] for l in lights if l["fixture"] and light_strength(l)]
    # Props whose models the game shows in play (as ue_export_props.py names them): only those are hidden then.
    in_play = {re.sub(r"[^a-z0-9_]+", "_", m["name"][len("models/"):-len(".mdl")]) for m in play_models}
    nfit = 0
    for p in props:
        mesh = prop_meshes.get(p["model"])
        if not mesh:
            continue
        rot = unreal.MathLibrary.make_rot_from_xz(unreal.Vector(*p["x"]), unreal.Vector(*p["z"]))
        a = place(mesh, unreal.Vector(*p["pos"]), rot)
        a.set_folder_path("Props")
        if p["kind"] != "static" and p["model"] in in_play:  # in play the game's own, posed by the plugin
            a.tags = ["bl_dynamic"]
        o, e = a.get_actor_bounds(False)
        if any(all(abs(b[c] - (o.x, o.y, o.z)[c]) <= (e.x, e.y, e.z)[c] + 10 for c in range(3)) for b in bulbs):
            a.static_mesh_component.set_editor_property("cast_shadow", False)
            nfit += 1
    log("%d lamp fittings cast no shadow" % nfit)
    nl = ns = 0
    for l in lights:
        s = light_strength(l)
        if not s:
            continue
        cd, reach = s
        pos = unreal.Vector(*(l["bulb"] if l["fixture"] else l["pos"]))
        peak = max(cd)
        if peak <= 0:
            continue
        if l["type"] == 2:
            n = unreal.Vector(*l["normal"])
            a = eas.spawn_actor_from_class(unreal.SpotLight, pos, unreal.MathLibrary.make_rot_from_x(n))
            c = a.spot_light_component
            outer = math.degrees(math.acos(max(-1.0, min(1.0, l["stopdot2"]))))
            inner = math.degrees(math.acos(max(-1.0, min(1.0, l["stopdot"]))))
            c.set_editor_property("outer_cone_angle", min(outer, 80.0))
            c.set_editor_property("inner_cone_angle", min(inner, outer))
            ns += 1
        else:
            a = eas.spawn_actor_from_class(unreal.PointLight, pos, unreal.Rotator(0, 0, 0))
            c = a.point_light_component
        c.set_mobility(unreal.ComponentMobility.MOVABLE)
        c.set_editor_property("intensity_units", unreal.LightUnits.CANDELAS)
        c.set_editor_property("intensity", peak)
        c.set_light_color(unreal.LinearColor(cd[0] / peak, cd[1] / peak, cd[2] / peak, 1), True)
        c.set_editor_property("use_temperature", False)
        c.set_editor_property("attenuation_radius", reach)
        c.set_editor_property("source_radius", 2.0 if l["fixture"] else 10.0)
        c.set_editor_property("cast_shadows", bool(l["fixture"]))
        # Lumen's own bounce light is what the fills stand for in part: theirs is not bounced again.
        c.set_editor_property("indirect_lighting_intensity", 1.0 if l["fixture"] else 0.0)
        if l["style"]:  # flickering or switched: the plugin scales it by its style each frame
            a.tags = ["bl_style_%d" % l["style"]]
        a.set_folder_path("Lights")
        nl += 1
    log("%d lights (%d spots)" % (nl, ns))
    # The decals: each a box projecting its texture into the face behind it. A decal's texture
    # runs across along its box's z and down along its y, so x goes into the face, z along the
    # texture's s axis (y then along t); the box's half sizes are the texture's in the world.
    for dc in decals["decals"]:
        mi, size = dmats[dc["slot"]]
        n, s_ax = unreal.Vector(*dc["normal"]), unreal.Vector(*dc["s"])
        rot = unreal.MathLibrary.make_rot_from_xz(-n, s_ax)
        a = eas.spawn_actor_from_class(unreal.DecalActor, unreal.Vector(*dc["pos"]), rot)
        dcomp = a.decal
        dcomp.set_decal_material(mi)
        dcomp.set_editor_property("decal_size", unreal.Vector(4.0, size[1] / 2, size[0] / 2))
        a.set_actor_label(dc["slot"])
        a.set_folder_path("Decals")
    log("%d decals" % len(decals["decals"]))
    # The sky: a box far out, its faces the game's (Source's order: rt -y, lf +y, bk -x, ft +x);
    # none where the level has a sky system put in by hand, which gives the sky and its light.
    if sky["name"] and not hand_sky:
        msky = sky_material()
        obj = os.path.join(export, "sky.obj")
        s = 1.0
        quads = {"ft": [(s, s, s), (s, -s, s), (s, -s, -s), (s, s, -s)],
                 "bk": [(-s, -s, s), (-s, s, s), (-s, s, -s), (-s, -s, -s)],
                 "lf": [(-s, s, s), (s, s, s), (s, s, -s), (-s, s, -s)],
                 "rt": [(s, -s, s), (-s, -s, s), (-s, -s, -s), (s, -s, -s)],
                 "up": [(-s, s, s), (-s, -s, s), (s, -s, s), (s, s, s)],
                 "dn": [(s, s, -s), (s, -s, -s), (-s, -s, -s), (-s, s, -s)]}
        with open(obj, "w") as f:
            k = 0
            for side, q in quads.items():
                for v in q:
                    f.write("v %g %g %g\n" % v)
                f.write("vt 0 0\nvt 1 0\nvt 1 1\nvt 0 1\nusemtl sky_%s\n" % side)
                f.write("f %d/%d %d/%d %d/%d\n" % (k + 1, k + 1, k + 3, k + 3, k + 2, k + 2))
                f.write("f %d/%d %d/%d %d/%d\n" % (k + 1, k + 1, k + 4, k + 4, k + 3, k + 3))
                k += 4
        skymats = {}
        for side, png in sky["faces"].items():
            if png and tex.get(png):
                mi = instance("MI_sky_" + side, msky, tex[png], 0.0, 0.0)
                skymats["sky_" + side] = mi
        mesh = first_mesh(import_files([obj], "/Game/Meshes/%s/Sky" % mapname)[obj])
        if mesh:
            assign(mesh, skymats)
            a = place(mesh, unreal.Vector(0, 0, 0), unreal.Rotator(0, 0, 0))
            a.set_actor_scale3d(unreal.Vector(400000, 400000, 400000))
            a.static_mesh_component.set_editor_property("cast_shadow", False)
            a.set_folder_path("Sky")
    has = lambda cls: any(isinstance(a, cls) for a in actors)
    if not hand_sky and not has(unreal.SkyLight):
        sl = eas.spawn_actor_from_class(unreal.SkyLight, unreal.Vector(0, 0, 0), unreal.Rotator(0, 0, 0))
        slc = sl.get_component_by_class(unreal.SkyLightComponent)
        slc.set_mobility(unreal.ComponentMobility.MOVABLE)
        slc.set_editor_property("real_time_capture", True)
        slc.set_editor_property("intensity", 0.05)  # the night sky: the game has no light from it
    if not has(unreal.PostProcessVolume):
        post_process(eas)
    # Reflections are screen space everywhere, for speed (Lumen keeps the light's bounces):
    # only that setting is changed on post process volumes already in the level.
    for a in actors:
        if isinstance(a, unreal.PostProcessVolume):
            st = a.get_editor_property("settings")
            if st.get_editor_property("override_reflection_method") and \
                    st.get_editor_property("reflection_method") != unreal.ReflectionMethod.SCREEN_SPACE:
                st.set_editor_property("reflection_method", unreal.ReflectionMethod.SCREEN_SPACE)
                a.set_editor_property("settings", st)
                log("%s: reflections now screen space" % a.get_actor_label())
    if not any(a.get_actor_label() == "GameCamera" for a in actors):
        cam = eas.spawn_actor_from_class(unreal.CameraActor, unreal.Vector(0, 0, 200), unreal.Rotator(0, 0, 0))
        cam.set_actor_label("GameCamera")
        cam.camera_component.set_editor_property("constrain_aspect_ratio", False)
    if IN_EDITOR:
        # The new meshes' distance fields, as init_unreal.py gives them on opening.
        from bl_lumen import lumen_ready
        lumen_ready()
        for folder in ("/Game/Textures", "/Game/Materials", "/Game/Meshes", "/Game/Models"):
            eal.save_directory(folder, only_if_is_dirty=True, recursive=True)
        log("%s rebuilt in the open editor (the level itself is left for you to save)" % level)
        return
    unreal.EditorLoadingAndSavingUtils.save_current_level()
    eal.save_directory("/Game", only_if_is_dirty=True, recursive=True)
    log("saved %s" % level)


def import_models(export, play_models, mats):
    """The models the game draws in play, at /Game/Models/<stem>: skinned ones as skeletal
    meshes (their bones flat under a root, at the origin), the rest as static meshes, each
    material slot (named as the glTF's materials) given its instance."""
    # Unreal puts each in a folder of its own: <stem>/SkeletalMeshes or <stem>/StaticMeshes.
    done = json.load(open(IMPORTED)) if os.path.exists(IMPORTED) else {}
    got, todo = {}, []
    for m in play_models:
        f = os.path.join(export, "models", m["stem"] + ".gltf")
        have = [p for p in ("/Game/Models/%s/%s/%s" % (m["stem"], k, m["stem"]) for k in ("SkeletalMeshes", "StaticMeshes"))
                if eal.does_asset_exist(p)]
        if have and done.get(f) == file_sum(f):
            got[f] = [unreal.load_asset(have[0])]
        else:
            todo.append(f)
    got.update(import_files(todo, "/Game/Models"))
    n = 0
    for f in got:
        for o in got.get(f) or []:
            if isinstance(o, unreal.SkeletalMesh):
                sm = list(o.get_editor_property("materials"))
                for k, s in enumerate(sm):
                    mi = mats.get(str(s.get_editor_property("material_slot_name")))
                    if mi and s.get_editor_property("material_interface") != mi:
                        s.set_editor_property("material_interface", mi)
                        sm[k] = s
                o.set_editor_property("materials", sm)
                n += 1
            elif isinstance(o, unreal.StaticMesh):
                assign(o, mats)
                n += 1
    log("%d of %d play models imported" % (n, len(play_models)))


def post_process(eas):
    """Fixed exposure, Lumen for light, screen space reflections, over the whole level."""
    ppv = eas.spawn_actor_from_class(unreal.PostProcessVolume, unreal.Vector(0, 0, 0), unreal.Rotator(0, 0, 0))
    ppv.set_editor_property("unbound", True)
    st = ppv.get_editor_property("settings")
    st.set_editor_property("override_auto_exposure_method", True)
    st.set_editor_property("auto_exposure_method", unreal.AutoExposureMethod.AEM_MANUAL)
    st.set_editor_property("override_auto_exposure_bias", True)
    st.set_editor_property("auto_exposure_bias", 0.0)
    st.set_editor_property("override_auto_exposure_apply_physical_camera_exposure", True)
    st.set_editor_property("auto_exposure_apply_physical_camera_exposure", False)
    st.set_editor_property("override_dynamic_global_illumination_method", True)
    st.set_editor_property("dynamic_global_illumination_method", unreal.DynamicGlobalIlluminationMethod.LUMEN)
    st.set_editor_property("override_reflection_method", True)
    st.set_editor_property("reflection_method", unreal.ReflectionMethod.SCREEN_SPACE)
    ppv.set_editor_property("settings", st)


main()
