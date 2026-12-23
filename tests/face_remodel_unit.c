// Face remodels (prop_remodel_faces): a draw of two square faces, one of them listed with a
// pyramid standing for it. Checks the listed face is swapped and the other kept as it was,
// the pyramid's points taking the face's other attributes (its lightmap coordinates)
// interpolated, and a draw without the listed face left alone. Built and run by
// tools/runtime_unit.sh; writes its list and file to a folder of its own under $TMPDIR.
#include <CommonCrypto/CommonDigest.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "prop_remodel.h"

static int failures, checks;

static void check(int ok, const char *what)
{
    checks++;
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

struct vert { float pos[3], normal[3], uv[2], lm[2]; };

static int by_point(const void *a, const void *b)
{
    const int32_t *x = a, *y = b;
    for (int k = 0; k < 3; k++)
        if (x[k] != y[k]) return x[k] < y[k] ? -1 : 1;
    return 0;
}

static unsigned long long key_of(const struct vert *v, int n)
{
    int32_t q[16][3];
    for (int i = 0; i < n; i++)
        for (int k = 0; k < 3; k++) q[i][k] = (int32_t)lrintf(v[i].pos[k] * 16);
    qsort(q, (size_t)n, sizeof *q, by_point);  // all distinct here
    uint8_t d[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(q, (CC_LONG)(n * 12), d);
    unsigned long long k = 0;
    for (int i = 0; i < 8; i++) k = k << 8 | d[i];
    return k;
}

int main(void)
{
    char dir[1024];
    const char *tmp = getenv("TMPDIR");
    snprintf(dir, sizeof dir, "%s/face_remodel_unit.d", tmp ? tmp : "/tmp");
    char sub[1200];
    mkdir(dir, 0755);
    snprintf(sub, sizeof sub, "%s/faces", dir), mkdir(sub, 0755);
    snprintf(sub, sizeof sub, "%s/faces/test", dir), mkdir(sub, 0755);
    snprintf(sub, sizeof sub, "%s/faces/test/plaster@archa", dir), mkdir(sub, 0755);

    // Face A: the square 0..10 in x and z at y 0, facing -y; face B beside it, 10..20.
    struct vert v[8] = {
        {{1, 1, 1}, {0, -1, 0}, {0, 0}, {0.0f, 0.0f}}, {{11, 1, 1}, {0, -1, 0}, {1, 0}, {0.5f, 0.0f}},
        {{11, 1, 11}, {0, -1, 0}, {1, 1}, {0.5f, 0.5f}}, {{1, 1, 11}, {0, -1, 0}, {0, 1}, {0.0f, 0.5f}},
        {{11, 1, 1}, {0, -1, 0}, {0, 0}, {0.6f, 0.0f}}, {{21, 1, 1}, {0, -1, 0}, {1, 0}, {1.0f, 0.0f}},
        {{21, 1, 11}, {0, -1, 0}, {1, 1}, {1.0f, 0.5f}}, {{11, 1, 11}, {0, -1, 0}, {0, 1}, {0.6f, 0.5f}},
    };
    uint32_t idx[12] = {0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7};
    // A's remodel: a pyramid, apex 2 units out from the middle.
    float mesh[5][8] = {
        {1, 1, 1, 0, -1, 0, 0, 0}, {11, 1, 1, 0, -1, 0, 1, 0}, {11, 1, 11, 0, -1, 0, 1, 1},
        {1, 1, 11, 0, -1, 0, 0, 1}, {6, -1, 6, 0, -1, 0, 0.5f, 0.5f},
    };
    uint32_t tris[4][3] = {{0, 1, 4}, {1, 2, 4}, {2, 3, 4}, {3, 0, 4}};
    char path[1400];
    snprintf(path, sizeof path, "%s/faces/test/plaster@archa/0.msh", dir);
    FILE *f = fopen(path, "wb");
    if (!f) {
        printf("FAIL cannot write %s\n", path);
        return 1;
    }
    uint32_t h[4] = {0, 5, 4, 0};
    memcpy(h, "BLPM", 4);
    fwrite(h, 4, 4, f), fwrite(mesh, sizeof mesh, 1, f), fwrite(tris, sizeof tris, 1, f);
    fclose(f);
    snprintf(path, sizeof path, "%s/index.txt", dir);
    f = fopen(path, "w");
    fprintf(f, "%016llx 2 faces/test/plaster@archa/0.msh\n", key_of(v, 4));
    fclose(f);
    prop_remodel_use_dir(dir);

    check(prop_remodel_face_material("materials/plaster/archa"), "the face's material is listed");
    check(prop_remodel_face_material("materials/PLASTER/ARCHA"), "its name in capitals too");
    check(!prop_remodel_face_material("materials/plaster/archb"), "another material is not");

    struct prop_elem el[4] = {{0, 0, 2, 0, 0}, {0, 12, 2, 3, 0}, {0, 24, 1, 5, 0}, {0, 32, 1, 5, 1}};
    struct prop_in in = {.el = el, .nel = 4, .idx = idx, .ntris = 4};
    in.data[0] = (const uint8_t *)v, in.stride[0] = sizeof *v, in.nverts[0] = 8;
    struct prop_out out;
    char name[256] = "";
    uint32_t swapped = 0;
    int ok = prop_remodel_faces(&in, &out, name, sizeof name, &swapped);
    check(ok && swapped == 1, "the listed face is swapped");
    check(!strcmp(name, "faces/test/plaster@archa/0.msh"), "named by its file");
    check(out.nverts == 9 && out.nidx == 18, "4 vertices kept and 5 added, 2 triangles kept and 4 added");
    const struct vert *o = (const struct vert *)out.data[0];
    int kept = out.nverts == 9;
    for (int i = 0; kept && i < 4; i++) kept = !memcmp(&o[i], &v[4 + i], sizeof *o);
    check(kept, "the other face's vertices as they were");
    int tri_ok = out.nidx == 18;
    for (int i = 0; tri_ok && i < 6; i++) tri_ok = out.idx[i] < 4;
    for (int i = 6; tri_ok && i < 18; i++) tri_ok = out.idx[i] >= 4 && out.idx[i] < 9;
    check(tri_ok, "the kept triangles first, then the remodel's");
    const struct vert *apex = out.nverts == 9 ? &o[8] : NULL;
    check(apex && fabsf(apex->pos[1] + 1) < 1e-6f && fabsf(apex->uv[0] - 0.5f) < 1e-6f,
          "the apex at the remodel's point and UV");
    check(apex && fabsf(apex->lm[0] - 0.25f) < 1e-5f && fabsf(apex->lm[1] - 0.25f) < 1e-5f,
          "the apex's lightmap coordinates from the face's middle");
    prop_smooth_free(&out);

    uint32_t only_b[6] = {4, 5, 6, 4, 6, 7};
    in.idx = only_b, in.ntris = 2;
    check(!prop_remodel_faces(&in, &out, name, sizeof name, &swapped) && swapped == 0, "a draw without it left alone");

    printf("%d/%d checks passed\n", checks - failures, checks);
    return failures != 0;
}
