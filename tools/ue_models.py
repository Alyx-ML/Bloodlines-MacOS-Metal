#!/usr/bin/env python3
"""The game's models for the Unreal Engine 5 version's play mode (unreal/README.md): everything
the game draws as a model (people, the player's arms and weapons, doors, cars, props) is
shown in Unreal as the game poses it, frame by frame.

    python3 tools/ue_models.py sm_hub_1 <out dir> [--game DIR]

Writes two things.

The runtime's index (build/ue_scene/, made once for every model in the game's files, then
kept): models.txt, one model a line, its line number its id; index.txt, one line per strip
the game draws, at every level of detail ("key triangles model level checkx checky checkz
material slot:bone,...", the material its texture's file name). A model's
meshes are drawn a strip at a time (mdl_extract.py), each with its bones loaded in its own
slots of the vertex shader's constants; the key is the first 16 hex digits of the SHA-1 of
the strip's vertex numbers (u32, counted from the lowest), as prop_pack.py keys a mesh, and
the check point is where the strip's lowest-numbered vertex is in the model's pose, which
the draw's vertices must have there. Models that share parts (one body, several heads)
list the same strips: the runtime (ue_scene.c) keeps those whose material is the texture the
draw has, puts a person's strips together by the bones they share, and the model is the
one that has them all. It reads each recognised strip's
bones from the constants and hands Unreal every model it drew that frame, with every bone's
matrix from the model's pose to the world.

Unreal's models (<out>/models/<stem>.gltf, model_stem; glTF 2.0 with the data in a .bin beside it), for
the models this map can draw: the models its entities name (not its static props, which
tools/ue_export_props.py places), the player's (bodies, and weapons held and in view), and
those the game was seen drawing in it
(build/ue_play/models_seen_<map>.txt, written in play mode). A model with one bone is a
plain mesh, placed by that bone's matrix; one with more is skinned to a flat skeleton, a
root and every bone under it at the origin (named b<number>_<name>), so that each bone's place in the world is
exactly the matrix the game gives it. Its vertices stay in the model's pose. The axes:
glTF's (x, y, z) are the game's (x, z, -y) in metres, which Unreal's importer turns into
its own (the game's x, -y, z in centimetres). Remodelled meshes (build/remodels) take the
place of the game's as in ue_export_props.py, and the materials and textures are found the
same way (model_materials.json, as prop_materials.json), a character's from the port's own
maps for it (build/textures/characters: its normal and roughness maps and upscaled colour). models.json lists each model's id,
name, file, bone count and materials; static_props.txt the map's static props ("id x y z",
the game's units), which the game draws too and Unreal already has.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mdl_extract  # noqa: E402
import tex_extract  # noqa: E402
import ue_export_props as uep  # noqa: E402

INDEX = os.path.join(HERE, "..", "build", "ue_scene")
M = 0.0254  # metres a game unit


def strip_key(idx):
    low = min(idx)
    return hashlib.sha1(struct.pack(f"<{len(idx)}I", *(i - low for i in idx))).hexdigest()[:16], low


def build_index(game, idx):
    """models.txt and index.txt for every model in the game's files and the patch's."""
    os.makedirs(INDEX, exist_ok=True)
    names = {n for n in idx if n.endswith(".mdl")}
    patch = os.path.join(game, "Unofficial_Patch")
    for r, _, fs in os.walk(os.path.join(patch, "models")):  # the patch's own, which the game runs with
        names |= {os.path.relpath(os.path.join(r, f), patch).lower() for f in fs if f.lower().endswith(".mdl")}
    names = sorted(names)
    lines, refused = [], 0
    for mid, name in enumerate(names):
        mdl = tex_extract.read(game, idx, name)
        vtx = mdl and tex_extract.read(game, idx, name[:-4] + ".dx80.vtx")
        try:
            if not mdl or not vtx:
                raise mdl_extract.Refused("no .dx80.vtx")
            m = mdl_extract.parse(mdl, vtx, jointed=True, lods=True)
        except Exception:  # noqa: BLE001 (any model the reader cannot take is left out)
            refused += 1
            continue
        for me in m["meshes"]:
            for st in me["strips"]:
                if len(st["idx"]) < 3:
                    continue
                key, low = strip_key(st["idx"])
                p = m["verts"][st["verts"][low]]
                slots = ",".join("%d:%d" % kv for kv in sorted(st["slots"].items())) or "0:0"
                mat = re.sub(r"\s+", "_", me["material"].replace("\\", "/").split("/")[-1].lower()) or "-"
                lines.append("%s %d %d %d %.3f %.3f %.3f %s %s" % (key, len(st["idx"]) // 3, mid, st["lod"], p[0], p[1], p[2],
                                                                   mat, slots))
    with open(os.path.join(INDEX, "models.txt"), "w") as f:
        f.write("\n".join(names) + "\n")
    with open(os.path.join(INDEX, "index.txt"), "w") as f:
        f.write("\n".join(lines) + "\n")
    print("index: %d models (%d not readable), %d strips" % (len(names), refused, len(lines)))
    return names


def character_maps(m):
    """The port's own maps for a character's texture (build/textures/characters/<texture>: _n
    the normal map, _r the roughness, _u the upscaled colour), over what m has."""
    base = os.path.join(HERE, "..", "build", "textures", "characters", m["texture"])
    if m["texture"] and os.path.exists(base + "_n.png"):
        m["normal"] = os.path.abspath(base + "_n.png")
        if os.path.exists(base + "_r.png"):
            m["rough"] = os.path.abspath(base + "_r.png")
        if os.path.exists(base + "_u.png"):
            m["png"] = os.path.abspath(base + "_u.png")
    return m


def model_stem(name):
    """The model's name in Unreal: m_<file name>_<6 hex digits of the MD5 of its path>, short
    enough for Unreal's paths (the plugin makes it the same way)."""
    base = re.sub(r"[^a-z0-9_]+", "_", os.path.basename(name)[:-4])
    return "m_%s_%s" % (base, hashlib.md5(name.encode()).hexdigest()[:6])


def to_gltf(p):
    return (p[0] * M, p[2] * M, -p[1] * M)


def write_gltf(path, m, slots):
    """m (mdl_extract.parse) as glTF: one primitive per mesh, material named by its slot."""
    skinned = len(m["bones"]) > 1
    used = sorted({i for me in m["meshes"] for t in me["tris"] for i in t})
    remap = {v: i for i, v in enumerate(used)}
    blob = bytearray()
    views, accessors = [], []

    def add(data, comp, kind, count, target=None, minmax=None):
        while len(blob) % 4:
            blob.append(0)
        views.append(dict(buffer=0, byteOffset=len(blob), byteLength=len(data), **({"target": target} if target else {})))
        blob.extend(data)
        a = dict(bufferView=len(views) - 1, componentType=comp, count=count, type=kind)
        if minmax:
            a["min"], a["max"] = minmax
        accessors.append(a)
        return len(accessors) - 1

    pos = [to_gltf(m["verts"][v][:3]) for v in used]
    lo = [min(p[k] for p in pos) for k in range(3)]
    hi = [max(p[k] for p in pos) for k in range(3)]
    attrs = dict(POSITION=add(b"".join(struct.pack("<3f", *p) for p in pos), 5126, "VEC3", len(pos), 34962, (lo, hi)))
    nrm = []
    for v in used:
        n = to_gltf(m["verts"][v][3:6])
        k = (n[0] ** 2 + n[1] ** 2 + n[2] ** 2) ** 0.5 or 1
        nrm.append((n[0] / k, n[1] / k, n[2] / k))
    attrs["NORMAL"] = add(b"".join(struct.pack("<3f", *n) for n in nrm), 5126, "VEC3", len(nrm), 34962)
    attrs["TEXCOORD_0"] = add(b"".join(struct.pack("<2f", *m["verts"][v][6:8]) for v in used), 5126, "VEC2", len(used), 34962)
    if skinned:
        joints, weights = bytearray(), bytearray()
        for v in used:
            w, b = m["skin"][v]
            joints += struct.pack("<4H", b[0] + 1, b[1] + 1, b[2] + 1, 0)
            weights += struct.pack("<4f", w[0], w[1], w[2], 0.0)
        attrs["JOINTS_0"] = add(bytes(joints), 5123, "VEC4", len(used), 34962)
        attrs["WEIGHTS_0"] = add(bytes(weights), 5126, "VEC4", len(used), 34962)
    prims, materials = [], []
    for me, slot in zip(m["meshes"], slots):
        if not me["tris"]:
            continue
        if slot not in materials:
            materials.append(slot)
        # Each triangle reversed: the game's turn clockwise about their normal, glTF's the other way.
        data = b"".join(struct.pack("<3I", remap[t[0]], remap[t[2]], remap[t[1]]) for t in me["tris"])
        prims.append(dict(attributes=attrs, indices=add(data, 5125, "SCALAR", 3 * len(me["tris"]), 34963),
                          material=materials.index(slot)))
    nodes = [dict(name="model", mesh=0)]
    doc = dict(asset=dict(version="2.0", generator="tools/ue_models.py"), scene=0, scenes=[dict(nodes=[0])],
               meshes=[dict(name=os.path.basename(path)[:-5], primitives=prims)],
               materials=[dict(name=s) for s in materials])
    if skinned:
        # The flat skeleton: a root, then every bone under it, all at the origin.
        nb = len(m["bones"])
        # Named b<number>_<the game's name>: the plugin finds each bone by its number.
        names = ["b%03d_%s" % (i, re.sub(r"[^A-Za-z0-9_]", "_", b["name"])) for i, b in enumerate(m["bones"])]
        nodes.append(dict(name="bl_root", children=list(range(2, 2 + nb))))
        nodes += [dict(name=n) for n in names]
        ident = struct.pack("<16f", 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1)
        ibm = add(ident * (nb + 1), 5126, "MAT4", nb + 1)
        nodes[0]["skin"] = 0
        doc["skins"] = [dict(joints=list(range(1, 2 + nb)), skeleton=1, inverseBindMatrices=ibm)]
        doc["scenes"][0]["nodes"] = [0, 1]
    doc["nodes"] = nodes
    doc["accessors"], doc["bufferViews"] = accessors, views
    binname = os.path.basename(path)[:-5] + ".bin"
    doc["buffers"] = [dict(byteLength=len(blob), uri=binname)]
    with open(os.path.join(os.path.dirname(path), binname), "wb") as f:
        f.write(blob)
    with open(path, "w") as f:
        json.dump(doc, f)
    return materials


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("map")
    ap.add_argument("out")
    ap.add_argument("--game", default=os.path.abspath(os.path.join(HERE, "..", "..")))
    a = ap.parse_args()
    idx = tex_extract.vpk_index(a.game)
    listed = os.path.join(INDEX, "models.txt")
    index = os.path.join(INDEX, "index.txt")
    with open(index) if os.path.exists(index) else open(os.devnull) as f:
        current = len(f.readline().split()) == 9  # made with the levels of detail and materials
    names = open(listed).read().split() if os.path.exists(listed) and current else build_index(a.game, idx)
    ids = {n: i for i, n in enumerate(names)}
    # The models this map can draw: its entities' (static props apart) and those seen drawn.
    d = uep.read_map(a.game, idx, a.map)
    ents = d[struct.unpack_from("<i", d, 8)[0]:][:struct.unpack_from("<i", d, 12)[0]].decode("latin1")
    want = set()
    for body in re.findall(r"\{([^{}]*)\}", ents):
        kv = dict((k.lower(), v) for k, v in re.findall(r'"([^"]*)"\s+"([^"]*)"', body))
        mdl = kv.get("model", "").lower().replace("\\", "/")
        if mdl.endswith(".mdl") and kv.get("classname") != "prop_static":
            want.add(mdl)
    # The player's: every body (models/character/pc) and the weapons as held and in view.
    want |= {n for n in names if n.startswith("models/character/pc/") or
             (n.startswith("models/weapons/") and re.search(r"/(view|wield)/", n))}
    seen = os.path.join(HERE, "..", "build", "ue_play", "models_seen_%s.txt" % a.map)
    if os.path.exists(seen):
        want |= {l.strip() for l in open(seen) if l.strip()}
    props, _ = uep.placements(d)
    static = [p for p in props if p["kind"] == "static"]
    os.makedirs(os.path.join(a.out, "models"), exist_ok=True)
    out, mats, refused = [], {}, {}
    for name in sorted(want):
        if name not in ids:
            refused[name] = "not in the game's files"
            continue
        mdl = tex_extract.read(a.game, idx, name)
        vtx = mdl and tex_extract.read(a.game, idx, name[:-4] + ".dx80.vtx")
        try:
            if not mdl or not vtx:
                raise mdl_extract.Refused(".mdl or .dx80.vtx not found")
            m = mdl_extract.parse(mdl, vtx, jointed=True)
        except mdl_extract.Refused as e:
            refused[name] = str(e)
            continue
        if len(m["bones"]) <= 1:
            uep.remodel(name, m)
        slots = []
        for me in m["meshes"]:
            mat = me["material"].lower()
            key = "p_" + re.sub(r"[^a-z0-9_]+", "_", mat)
            if key not in mats:
                tex, glow, alpha = uep.material_texture(a.game, idx, m, mat)
                png = tex and uep.texture_png(a.game, idx, a.map, tex, a.out)
                mats[key] = character_maps(uep.with_pbr(dict(slot=key, name=mat, texture=tex or "", png=png or "",
                                                              glow=glow, see_through=alpha)))
            slots.append(key)
        stem = model_stem(name)
        write_gltf(os.path.join(a.out, "models", stem + ".gltf"), m, slots)
        out.append(dict(id=ids[name], name=name, stem=stem, bones=len(m["bones"]), materials=sorted(set(slots))))
    copied = {}
    for m in mats.values():
        for k in ("png", "normal", "rough"):
            if m.get(k):
                if m[k] not in copied:
                    rel = "tex/m%03d_%s" % (len(copied), re.sub(r"[^A-Za-z0-9_.-]+", "_", os.path.basename(m[k])))
                    with open(m[k], "rb") as s, open(os.path.join(a.out, rel), "wb") as t:
                        t.write(s.read())
                    copied[m[k]] = rel
                m[k] = copied[m[k]]
    json.dump(out, open(os.path.join(a.out, "models.json"), "w"), indent=0)
    json.dump(list(mats.values()), open(os.path.join(a.out, "model_materials.json"), "w"), indent=0)
    with open(os.path.join(a.out, "static_props.txt"), "w") as f:
        for p in static:
            if p["model"] in ids:
                f.write("%d %.2f %.2f %.2f\n" % (ids[p["model"]], *p["origin"]))
    print("%s: %d models for play (%d skinned), %d materials, %d static props; %d refused" %
          (a.map, len(out), sum(1 for m in out if m["bones"] > 1), len(mats), len(static), len(refused)))
    for k, v in sorted(refused.items()):
        print("  refused %s: %s" % (k, v))
    return 0


if __name__ == "__main__":
    sys.exit(main())
