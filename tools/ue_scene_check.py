#!/usr/bin/env python3
"""Checks the runtime's putting together of the game's strips into models (runtime/d3d9/
ue_scene.c) without the game: people whose models share parts, near each other and at
several levels of detail, are drawn strip by strip as the game draws them (each with its
bones' matrices in its slots, the constants kept from draw to draw), one part held back to
the end as a later pass would draw it and one drawn twice, through build/tests/ue_scene_unit;
each model it hands over must be the person's model (told from lookalikes by the textures
drawn) with every bone its strips load at the matrix given.

    python3 tools/ue_scene_check.py [--game DIR]
"""
import argparse
import math
import os
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mdl_extract  # noqa: E402
import tex_extract  # noqa: E402

PEOPLE = [  # model, level of detail, where
    ("models/character/npc/common/citizen/female2/female_citizen_2.mdl", 0, (0, 0, 0)),
    ("models/character/npc/common/citizen/female/female_citizen.mdl", 0, (40, 10, 0)),
    ("models/character/npc/common/citizen/female2/female_citizen_d.mdl", 2, (300, 0, 0)),
    ("models/character/npc/common/citizen/female3/female_citizen_3.mdl", 4, (2000, 50, 0)),
    ("models/character/npc/common/citizen/male/male_citizen_1.mdl", 0, (-500, 0, 0)),
    ("models/character/npc/unique/downtown/feedbag/feedbag.mdl", 0, (-470, 20, 0)),
    ("models/character/npc/common/citizen/male/male_citizen_1.mdl", 3, (-900, 0, 0)),
    ("models/character/pc/male/brujah/armor0/brujah_male_armor_0.mdl", 0, (-1900, 270, -120)),
]


def pose(person, bone, at):
    """A matrix for each bone of each person: turned about z, a little apart (3 rows of 4)."""
    a = 0.3 * person + 0.071 * bone
    c, s = math.cos(a), math.sin(a)
    return [c, -s, 0, at[0] + 0.5 * bone, s, c, 0, at[1] + 0.25 * bone, 0, 0, 1, at[2] + 0.125 * bone]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--game", default=os.path.abspath(os.path.join(HERE, "..", "..")))
    a = ap.parse_args()
    idx = tex_extract.vpk_index(a.game)
    names = open(os.path.join(HERE, "..", "build", "ue_scene", "models.txt")).read().split()
    draws, want = [], []
    for p, (name, lod, at) in enumerate(PEOPLE):
        m = mdl_extract.parse(tex_extract.read(a.game, idx, name), tex_extract.read(a.game, idx, name[:-4] + ".dx80.vtx"),
                              jointed=True, lods=True)
        mats, bones = {}, {}
        for me in m["meshes"]:
            for st in me["strips"]:
                if st["lod"] != lod or len(st["idx"]) < 3:
                    continue
                pos = b"".join(struct.pack("<3f", *m["verts"][v][:3]) for v in st["verts"])
                tri = struct.pack("<%dI" % len(st["idx"]), *st["idx"])
                mask = sum(1 << sl for sl in st["slots"])
                body = b"".join(struct.pack("<12f", *pose(p, st["slots"][sl], at)) for sl in range(64) if mask >> sl & 1)
                tex = ("materials/models/" + me["material"]).encode()  # as the runtime names a texture
                draws.append((p, struct.pack("<3I", len(st["idx"]) // 3, len(st["verts"]), len(tex)) + pos + tri + tex +
                              struct.pack("<Q", mask) + body))
                for b in st["slots"].values():
                    bones[b] = pose(p, b, at)
        want.append((names.index(name), bones))
    # One part of the second person held back to the end (a later pass), the first person's
    # first part drawn again.
    late = next(i for i, d in enumerate(draws) if d[0] == 1)
    draws.append(draws.pop(late + 1))
    draws.append(next(d for d in draws if d[0] == 0))
    path = os.path.join(HERE, "..", "build", "tests", "ue_scene_draws.bin")
    with open(path, "wb") as f:
        f.write(b"".join(d[1] for d in draws))
    r = subprocess.run([os.path.join(HERE, "..", "build", "tests", "ue_scene_unit"), path], capture_output=True, text=True)
    sys.stderr.write(r.stderr)
    got = []
    for line in r.stdout.splitlines():
        f = line.split()
        got.append((int(f[1]), {int(x.split(":")[0]): [float(v) for v in x.split(":")[1:]] for x in f[3:]}))
    bad = 0
    for p, (mid, bones) in enumerate(want):
        # The model handed over nearest this person's first bone.
        b0 = min(bones)
        near = [g for g in got if b0 in g[1] and all(abs(g[1][b0][k] - bones[b0][k]) < 1e-3 for k in (3, 7, 11))]
        if len(near) != 1:
            print("FAIL %s: %d models handed over for it" % (PEOPLE[p][0], len(near)))
            bad += 1
            continue
        gid, gb = near[0]
        wrong = [b for b, mtx in bones.items() if b not in gb or max(abs(x - y) for x, y in zip(gb[b], mtx)) > 1e-4]
        ok = not wrong and gid == mid
        print("%s %s lod %d: as %s, %d of %d bones right" % ("ok  " if ok else "FAIL", PEOPLE[p][0].split("/")[-1], PEOPLE[p][1],
                                                             names[gid].split("/")[-1], len(bones) - len(wrong), len(bones)))
        bad += not ok
    print("%d models handed over for %d people" % (len(got), len(PEOPLE)))
    sys.exit(1 if bad or len(got) != len(PEOPLE) else 0)


if __name__ == "__main__":
    main()
