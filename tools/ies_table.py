#!/usr/bin/env python3
"""The live lamps' light shapes (runtime/d3d9/ies_profiles.h) from measured light fixtures'
IES files (tools/ies, IESNA LM-63, type C photometry: 0 degrees straight down the fixture).

    python3 tools/ies_table.py

Each file's candela, the mean over its horizontal planes, as the angle from the fixture's
axis goes 0 to 180 degrees in whole degrees (linear between the measured angles, 0 past
the last one), scaled to a peak of 1; and the angle past which it stays under 2% of that
peak (how wide the fixture's light is). The files are the three.js examples' (examples/ies),
from the makers' published photometry.
"""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
# In this order: the narrow, the medium and the wide spot's (lm_bake.m picks by the cone).
FILES = ["els_dt106_track.ies", "bega_50899.ies", "bega_50975.ies"]


def read(path):
    text = open(path, errors="replace").read().split("TILT=NONE", 1)[1].split()
    v = [float(x) for x in text]
    nv, nh = int(v[3]), int(v[4])
    p = 13  # the 10 numbers of the first line, the 3 of the second
    va, cd = v[p:p + nv], v[p + nv + nh:p + nv + nh + nv * nh]
    mean = [sum(cd[h * nv + i] for h in range(nh)) / nh for i in range(nv)]
    out = []
    for a in range(181):
        if a > va[-1]:
            out.append(0.0)
            continue
        j = max(i for i in range(nv) if va[i] <= a)
        if j == nv - 1:
            out.append(mean[j])
            continue
        t = (a - va[j]) / (va[j + 1] - va[j])
        out.append(mean[j] * (1 - t) + mean[j + 1] * t)
    peak = max(out)
    out = [x / peak for x in out]
    cut = max(a for a in range(181) if out[a] >= 0.02)
    return out, cut


def main():
    rows, cuts = [], []
    for name in FILES:
        out, cut = read(os.path.join(HERE, "ies", name))
        rows.append(out)
        cuts.append(cut)
    dst = os.path.join(HERE, "..", "runtime", "d3d9", "ies_profiles.h")
    with open(dst, "w") as f:
        f.write("// Made by tools/ies_table.py from tools/ies; do not edit.\n")
        f.write(f"_Static_assert(BL_IES_N == {len(rows)} && BL_IES_STEPS == 181, \"lm_bake.h's sizes\");\n")
        f.write("const float bl_ies[BL_IES_N][BL_IES_STEPS] = {\n")
        for name, out in zip(FILES, rows):
            f.write(f"    {{  // {name}\n")
            for i in range(0, 181, 10):
                f.write("        " + " ".join(f"{x:.4f}f," for x in out[i:i + 10]) + "\n")
            f.write("    },\n")
        f.write("};\n")
        f.write("const float bl_ies_cut[BL_IES_N] = {" + ", ".join(f"{c}.0f" for c in cuts) + "};\n")
    print("wrote", os.path.normpath(dst), "cuts", cuts)


if __name__ == "__main__":
    main()
