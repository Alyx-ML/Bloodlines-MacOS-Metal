#!/usr/bin/env python3
"""A map's props and sky for the Unreal Engine 5 version (unreal/README.md), next to what
tests/ue_export wrote: each model the map places as an OBJ in Unreal's space, the props'
placements (props.json) and the sky's six faces (sky.json); then every texture the world's,
props' and sky's materials use copied to <out>/tex/ (Unreal's importer wants plain paths),
with each material's texture file in world_materials.json and prop_materials.json. The
output is the game's own art: it stays on the player's machine and is never committed or
shipped.

    python3 tools/ue_export_props.py sm_hub_1 <out dir> [--game DIR]

Props are the static props (the game lump's sprp, version 4: 56 bytes each, origin,
angles, model at 24, solid at 30, flags at 31, skin at 32) and the entities with a model
(prop_*, the entity lump's "model" keys), in their resting pose (mdl_extract.parse,
jointed). Unreal's space: centimetres (2.54 a unit), x forward, y right (the game's y
negated), z up. The OBJs are in the game's axes, scaled: Unreal's OBJ importer turns y round
itself (an OBJ's x, y, z become Unreal's x, -y, z) but keeps each triangle's corner order,
which then faces the other way, so the triangles are written reversed. Placements are in
Unreal's space, a rotation given as Unreal's x and z axes worked out from the game's angles
(pitch, yaw, roll applied as the engine does), so no angle convention has to be matched.
Textures: the port's own where it has them, as the game draws them now: the colour from
build/hires (tools/tex_pack.py: upscales and supplied -replace pictures, BC7, decoded
here), the normal and roughness maps from build/textures/maps/<any map>/<name>_n.png and
_r.png (tools/tex_normals.py, tools/tex_chord.py), how metallic as the renderer judges it
(material_metal in metal_render.m); else the map's exported ones (tools/tex_extract.py
--map), else decoded from the game's files. Remodelled props (build/remodels, from
tools/prop_pack.py: "BLPM", vertex and triangle counts, 8 floats a vertex as the game stores
it, 3 u32 a triangle) take the place of the meshes they replace, as in the game.
"""
import argparse
import io
import json
import math
import os
import re
import shutil
import struct
import sys
import zipfile

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mdl_extract  # noqa: E402
import tex_extract  # noqa: E402

SCALE = 2.54
BUILD = os.path.join(HERE, "..", "build")


def ue(p):
    return (p[0] * SCALE, -p[1] * SCALE, p[2] * SCALE)


def obj(p):
    return (p[0] * SCALE, p[1] * SCALE, p[2] * SCALE)


def angle_axes(pitch, yaw, roll):
    """The game's rotation (AngleMatrix) as Unreal's x and z axes."""
    sp, cp = math.sin(math.radians(pitch)), math.cos(math.radians(pitch))
    sy, cy = math.sin(math.radians(yaw)), math.cos(math.radians(yaw))
    sr, cr = math.sin(math.radians(roll)), math.cos(math.radians(roll))
    fwd = (cp * cy, cp * sy, -sp)
    up = (cr * sp * cy + sr * sy, cr * sp * sy - sr * cy, cr * cp)
    return (fwd[0], -fwd[1], fwd[2]), (up[0], -up[1], up[2])


def read_map(game, idx, name):
    for p in (os.path.join(game, "Unofficial_Patch", "maps", name + ".bsp"),):
        if os.path.exists(p):
            return open(p, "rb").read()
    return tex_extract.read(game, idx, "maps/%s.bsp" % name)


def placements(d):
    lump = [struct.unpack_from("<ii", d, 8 + 16 * i) for i in range(64)]
    out = []
    go = lump[35][0]
    for i in range(struct.unpack_from("<i", d, go)[0]):
        gid, _, ver, fo, fl = struct.unpack_from("<4sHHii", d, go + 4 + 16 * i)
        if gid != b"prps":
            continue
        if ver != 4:
            sys.exit("static props lump version %d, not 4" % ver)
        nn = struct.unpack_from("<i", d, fo)[0]
        names = [d[fo + 4 + 128 * k:fo + 132 + 128 * k].split(b"\0")[0].decode("latin1").lower() for k in range(nn)]
        p = fo + 4 + 128 * nn
        nl = struct.unpack_from("<i", d, p)[0]
        p += 4 + 2 * nl
        n = struct.unpack_from("<i", d, p)[0]
        p += 4
        for k in range(n):
            q = p + 56 * k
            o = struct.unpack_from("<3f", d, q)
            a = struct.unpack_from("<3f", d, q + 12)
            m = struct.unpack_from("<H", d, q + 24)[0]
            skin = struct.unpack_from("<i", d, q + 32)[0]
            if m < nn:
                out.append(dict(model=names[m], origin=o, angles=a, skin=skin, kind="static"))
    o, n = lump[0]
    ents = d[o:o + n].decode("latin1")
    sky = None
    for body in re.findall(r"\{([^{}]*)\}", ents):
        kv = dict((k.lower(), v) for k, v in re.findall(r'"([^"]*)"\s+"([^"]*)"', body))
        if kv.get("classname") == "worldspawn":
            sky = kv.get("skyname")
        m = kv.get("model", "").lower()
        if not m.startswith("models/") or not m.endswith(".mdl"):
            continue
        if not kv.get("classname", "").startswith("prop_"):
            continue
        org = tuple(float(x) for x in kv.get("origin", "0 0 0").split())
        ang = tuple(float(x) for x in kv.get("angles", "0 0 0").split())
        out.append(dict(model=m, origin=org, angles=ang, skin=int(kv.get("skin", "0") or 0), kind=kv["classname"]))
    return out, sky


def hires_png(tex, out_dir):
    """A PNG of the port's colour texture for materials/<tex> (build/hires/materials/<tex>.tex:
    "BLHR", format 98 = BC7, width, height, mipmap count, then the mipmaps), or None."""
    src = os.path.join(BUILD, "hires", "materials", tex + ".tex")
    if not os.path.exists(src):
        return None
    p = os.path.join(out_dir, "textures", "port", tex + ".png")
    if os.path.exists(p) and os.path.getmtime(p) >= os.path.getmtime(src):
        return p
    d = open(src, "rb").read()
    fmt, w, h, _ = struct.unpack_from("<4I", d, 4)
    if d[:4] != b"BLHR" or fmt != 98:
        return None
    size = max(1, (w + 3) // 4) * max(1, (h + 3) // 4) * 16
    # As a DDS (DX10 header, BC7), which Pillow decodes.
    hdr = bytearray(148)
    struct.pack_into("<4sIIIIII", hdr, 0, b"DDS ", 124, 0x1 | 0x2 | 0x4 | 0x1000 | 0x80000, h, w, size, 0)
    struct.pack_into("<II4s", hdr, 76, 32, 4, b"DX10")
    struct.pack_into("<I", hdr, 108, 0x1000)
    struct.pack_into("<5I", hdr, 128, 98, 3, 0, 1, 0)
    im = Image.open(io.BytesIO(bytes(hdr) + d[20:20 + size]))
    os.makedirs(os.path.dirname(p), exist_ok=True)
    im.save(p)
    return p


PBR = None


def pbr_maps(tex):
    """The port's normal and roughness maps for materials/<tex> (paths, or "") and how
    metallic it is."""
    global PBR
    if PBR is None:
        PBR, root = {}, os.path.join(BUILD, "textures", "maps")
        for mp in sorted(os.listdir(root)):
            for r, _, fs in os.walk(os.path.join(root, mp)):
                for f in fs:
                    if f.endswith("_n.png"):
                        PBR[os.path.relpath(os.path.join(r, f), os.path.join(root, mp))[:-6]] = os.path.join(r, f)
        PBR["#metal"] = {}
        chord = os.path.join(root, "chord_metal.txt")
        for line in open(chord) if os.path.exists(chord) else ():
            f = line.split()
            if len(f) == 2:
                PBR["#metal"][f[0]] = float(f[1])
    n = PBR.get(tex or "", "")
    r = n[:-6] + "_r.png" if n and os.path.exists(n[:-6] + "_r.png") else ""
    t = tex or ""
    metal = 1.0 if ("chrome" in t or "steel" in t) else PBR["#metal"].get(t, 0.8) if t.startswith("metal/") else 0.0
    return n and os.path.abspath(n), r and os.path.abspath(r), metal


def with_pbr(m):
    m["normal"], m["rough"], m["metal"] = pbr_maps(m.get("texture"))
    return m


def texture_png(game, idx, mapname, tex, out_dir):
    """A PNG of materials/<tex>: the port's (hires_png), else the map's export (its upscale
    first), else decoded here."""
    port = hires_png(tex, out_dir)
    if port:
        return os.path.abspath(port)
    base = os.path.join(HERE, "..", "build", "textures", "maps", mapname, tex)
    for p in (base + "-seedvr2.png", base + ".png"):
        if os.path.exists(p):
            return os.path.abspath(p)
    tth, ttz = (tex_extract.read(game, idx, "materials/%s.%s" % (tex, e)) for e in ("tth", "ttz"))
    if not tth or not ttz:
        return None
    p = os.path.join(out_dir, "textures", tex + ".png")
    if not os.path.exists(p):
        rgba = tex_extract.texture(tth, ttz)
        if rgba is None:  # a format the decoder does not know
            return None
        os.makedirs(os.path.dirname(p), exist_ok=True)
        Image.fromarray(rgba).save(p)
    return p


def material_texture(game, idx, m, mat):
    dirs = [re.sub("/+", "/", c.lower().replace("\\", "/")) for c in m["cd"]]
    for dr in dirs:
        vmt = tex_extract.read(game, idx, "materials/" + dr + mat.lower() + ".vmt")
        if not vmt:
            continue
        txt = vmt.decode("latin1")
        base = re.search(r'"?\$basetexture"?\s+"?([^"\s]+)', txt, re.I)
        glow = 1 if re.search(r"unlitgeneric", txt, re.I) else 2 if re.search(r"\$selfillum\s+\"?1", txt, re.I) else 0
        alpha = 1 if re.search(r"\$(alphatest|translucent)\s+\"?1", txt, re.I) else 0
        tex = base and re.sub("/+", "/", base.group(1).lower().replace("\\", "/")).lstrip("/")
        return tex, glow, alpha
    return None, 0, 0


def remodel(name, m):
    """Puts the port's remodels of the model's meshes (build/remodels/<model>/<mesh>.msh) in
    place of those meshes in m; whether there were any."""
    rel = name.lower()[len("models/"):-len(".mdl")]
    done = False
    for k, me in enumerate(m["meshes"]):
        path = os.path.join(BUILD, "remodels", rel, "%d.msh" % k)
        if not os.path.exists(path):
            continue
        d = open(path, "rb").read()
        if d[:4] != b"BLPM":
            continue
        nv, nt = struct.unpack_from("<II", d, 4)
        first = len(m["verts"])
        m["verts"] += [struct.unpack_from("<8f", d, 16 + 32 * i) for i in range(nv)]
        o = 16 + 32 * nv
        me["tris"] = [tuple(first + x for x in struct.unpack_from("<3I", d, o + 12 * t)) for t in range(nt)]
        done = True
    return done


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("map")
    ap.add_argument("out")
    ap.add_argument("--game", default=os.path.abspath(os.path.join(HERE, "..", "..")))
    a = ap.parse_args()
    idx = tex_extract.vpk_index(a.game)
    d = read_map(a.game, idx, a.map)
    props, sky = placements(d)
    os.makedirs(os.path.join(a.out, "props"), exist_ok=True)
    models, mats, placed, refused = {}, {}, [], {}
    remodels = 0
    for pr in props:
        name = pr["model"]
        if name.startswith(("models/character/", "models/weapons/")):
            continue
        if name not in models and name not in refused:
            mdl = tex_extract.read(a.game, idx, name)
            vtx = mdl and tex_extract.read(a.game, idx, name[:-4] + ".dx80.vtx")
            try:
                if not mdl or not vtx:
                    raise mdl_extract.Refused(".mdl or .dx80.vtx not found")
                m = mdl_extract.parse(mdl, vtx, jointed=True)
            except mdl_extract.Refused as e:
                refused[name] = str(e)
                continue
            stem = re.sub(r"[^a-z0-9_]+", "_", name[len("models/"):-4])
            slots = []
            for me in m["meshes"]:
                mat = me["material"].lower()
                key = "p_" + re.sub(r"[^a-z0-9_]+", "_", mat)
                if key not in mats:
                    tex, glow, alpha = material_texture(a.game, idx, m, mat)
                    png = tex and texture_png(a.game, idx, a.map, tex, a.out)
                    mats[key] = with_pbr(dict(slot=key, name=mat, texture=tex or "", png=png or "", glow=glow,
                                              see_through=alpha))
                slots.append(key)
            remodelled = remodel(name, m)
            with open(os.path.join(a.out, "props", stem + ".obj"), "w") as f:
                f.write("# %s (tools/ue_export_props.py)\n" % name)
                for p in m["verts"]:
                    f.write("v %.4f %.4f %.4f\n" % obj(p[:3]))
                for p in m["verts"]:
                    f.write("vt %.5f %.5f\n" % (p[6], 1 - p[7]))
                for p in m["verts"]:
                    f.write("vn %.4f %.4f %.4f\n" % tuple(p[3:6]))
                for me, key in zip(m["meshes"], slots):
                    f.write("usemtl %s\n" % key)
                    for t in me["tris"]:
                        i, j, k = (x + 1 for x in t)
                        f.write("f %d/%d/%d %d/%d/%d %d/%d/%d\n" % (i, i, i, k, k, k, j, j, j))
            if remodelled:
                remodels += 1
            models[name] = stem
        if name not in models:
            continue
        x, z = angle_axes(*pr["angles"])
        placed.append(dict(model=models[name], pos=ue(pr["origin"]), x=x, z=z, kind=pr["kind"]))
    faces = {}
    if sky:
        for side in ("rt", "lf", "bk", "ft", "up", "dn"):
            faces[side] = texture_png(a.game, idx, a.map, "skybox/" + sky + side, a.out) or ""
    # The world's materials (tests/ue_export's materials.json): the map compiler's copies
    # (maps/<map>/..., cubemaps baked in, in the map's own packed files) are patches that
    # include the material they copy, whose $basetexture is theirs too.
    world = json.load(open(os.path.join(a.out, "materials.json")))
    o, n = struct.unpack_from("<ii", d, 8 + 16 * 40)
    pak = zipfile.ZipFile(io.BytesIO(d[o:o + n]))
    packed = {x.lower(): x for x in pak.namelist()}
    for w in world:
        n = w["name"].lower()
        if w["texture"] or not n.startswith("maps/"):
            pass
        elif "materials/%s.vmt" % n in packed:
            txt = pak.read(packed["materials/%s.vmt" % n]).decode("latin1")
            inc = re.search(r'"include"\s+"([^"]+)"', txt, re.I)
            base = re.search(r'"?\$basetexture"?\s+"?([^"\s]+)', txt, re.I)
            if not base and inc:
                path = inc.group(1).lower().replace("\\", "/")
                path = path if path.startswith("materials/") else "materials/" + path
                vmt = tex_extract.read(a.game, idx, path if path.endswith(".vmt") else path + ".vmt")
                base = vmt and re.search(r'"?\$basetexture"?\s+"?([^"\s]+)', vmt.decode("latin1"), re.I)
            if base:
                w["texture"] = re.sub("/+", "/", base.group(1).lower().replace("\\", "/")).lstrip("/")
        w["png"] = (w["texture"] and texture_png(a.game, idx, a.map, w["texture"], a.out)) or ""
        with_pbr(w)
    # The decals (tests/ue_export's decals.json): each material's texture, and its size in the
    # world as the engine gives it, the texture's own size (its .tth header) in units times
    # $decalscale.
    decals = json.load(open(os.path.join(a.out, "decals.json")))
    dmats = {}
    for dc in decals:
        mat = dc["material"]
        if mat not in dmats:
            vmt = (pak.read(packed["materials/%s.vmt" % mat]) if "materials/%s.vmt" % mat in packed else
                   tex_extract.read(a.game, idx, "materials/%s.vmt" % mat))
            txt = vmt.decode("latin1") if vmt else ""
            base = re.search(r'"?\$basetexture"?\s+"?([^"\s]+)', txt, re.I)
            scale = re.search(r'"?\$decalscale"?\s+"?([0-9.]+)', txt, re.I)
            tex = base and re.sub("/+", "/", base.group(1).lower().replace("\\", "/")).lstrip("/")
            tth = tex and tex_extract.read(a.game, idx, "materials/%s.tth" % tex)
            v = tth.find(b"VTF\0") if tth else -1
            w, h = struct.unpack_from("<HH", tth, v + 16) if v >= 0 else (0, 0)
            k = float(scale.group(1)) if scale else 1.0
            dmats[mat] = dict(slot="d_" + re.sub(r"[^a-z0-9_]+", "_", mat), name=mat, texture=tex or "",
                              png=(tex and texture_png(a.game, idx, a.map, tex, a.out)) or "",
                              size=[w * k * SCALE, h * k * SCALE])
        dc["slot"] = dmats[mat]["slot"]
    decals = [dc for dc in decals if dmats[dc["material"]]["png"] and dmats[dc["material"]]["size"][0] > 0]
    copied = {}

    def local(png):
        if not png:
            return ""
        if png not in copied:
            rel = "tex/%03d_%s" % (len(copied), re.sub(r"[^A-Za-z0-9_.-]+", "_", os.path.basename(png)))
            shutil.copyfile(png, os.path.join(a.out, rel))
            copied[png] = rel
        return copied[png]

    os.makedirs(os.path.join(a.out, "tex"), exist_ok=True)
    port = sum(1 for m in world + list(mats.values()) if "/textures/port/" in m["png"])
    for m in world + list(mats.values()) + list(dmats.values()):
        for k in ("png", "normal", "rough"):
            if k in m:
                m[k] = local(m[k])
    faces = {k: local(v) for k, v in faces.items()}
    json.dump(world, open(os.path.join(a.out, "world_materials.json"), "w"), indent=0)
    json.dump(placed, open(os.path.join(a.out, "props.json"), "w"), indent=0)
    json.dump(list(mats.values()), open(os.path.join(a.out, "prop_materials.json"), "w"), indent=0)
    json.dump(dict(name=sky or "", faces=faces), open(os.path.join(a.out, "sky.json"), "w"), indent=1)
    json.dump(dict(materials=[m for m in dmats.values() if m["png"]], decals=decals),
              open(os.path.join(a.out, "decals_placed.json"), "w"), indent=0)
    print("%d textures copied; world materials without a texture: %d; port colour textures %d, normal maps %d; "
          "%d models remodelled" % (len(copied), sum(1 for w in world if not w["png"]),
                                     port,
                                     sum(1 for m in world + list(mats.values()) if m.get("normal")), remodels))
    print("%s: %d props placed from %d models (%d models refused), %d materials, sky %s, %d decals" %
          (a.map, len(placed), len(models), len(refused), len(mats), sky, len(decals)))
    for k, v in sorted(refused.items()):
        print("  refused %s: %s" % (k, v))
    return 0


if __name__ == "__main__":
    sys.exit(main())
