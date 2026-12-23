// The static props' collision models, placed (bl_props.h).
//
// The static props lump (game lump "sprp", version 4): the model names (128 bytes each),
// the leaves each prop is in, then 56 bytes per prop: origin, angles, model, first leaf,
// leaf count, solid type, flags (0x10: casts no shadow), skin, fade distances, lighting
// origin.
//
// Bloodlines' archives (.vpk): the directory at the end, its file count and offset in the
// last 9 bytes; per file its name's length, the name, offset and size.
//
// A .phy: a 16-byte header (its size, an id, the number of solids, a checksum), then per
// solid its size and an IVP compact surface, the old Havok format without later Source versions'
// "VPHY" header. The surface's ledge tree leads to its convex pieces (ledges), each a list
// of triangles over a point array, in metres with Y and Z swapped and Y negated.
//
// Box props (solid type 3) cast their model's box; props without a .phy (bar tables) their
// visible mesh, as the 2004 bake shows. Bloodlines' own .mdl (version 2531, names 128
// bytes long, the vertices in the .mdl; its hull's corners at 0xb4 and 0xc0) and
// .dx80.vtx (version 107). The .mdl's body parts at 0x140 (count, offset), 16 bytes each
// (name, model count, base, model offset); a model is a 128-byte name, then type, radius, mesh count and offset, vertex count and offset,
// tangent offset, vertex format and six floats; meshes are 60 bytes (material, model
// offset, vertex count, first vertex). Vertex format 0: 44 bytes, the position as floats
// at 12; 1 and 2: 12 and 8 bytes, the position three 16-bit steps from the model's
// minimum (its first three floats) by its step size (the last three). The .vtx: a 36-byte
// header (body parts' count and offset at 28), then body parts, models (LOD count and
// offset), LODs (mesh count and offset, switch point), meshes (strip group count and
// offset), all as in later Source versions but for the strip groups: 20 bytes, the vertex and index
// counts as 16 bits, flags, and the offsets of a vertex table (16-bit vertex numbers in
// the mesh), the indices (triangle lists) and the strips.
//
// A prop's colour, for the light it gives back (lm_bake.m): the .mdl's textures at 0x124
// (count, offset; 20 bytes each, the name's offset from the entry first), its material
// folders at 0x12c (count, offset of name offsets) and its skins at 0x134 (references per
// family, families, offset of 16-bit texture numbers); the first family's textures, each
// the first folder holding its .vmt, whose $basetexture's .tth (Troika's header, then a
// VTF 7.x one) gives its mean colour, linear, at 0x20 into the VTF header.
#include "bl_props.h"
#include <ctype.h>
#include <dirent.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <zlib.h>

static int rd32(const uint8_t *p) { int v; memcpy(&v, p, 4); return v; }
static float rdf(const uint8_t *p) { float v; memcpy(&v, p, 4); return v; }
static int rd16(const uint8_t *p) { int16_t v; memcpy(&v, p, 2); return v; }

// The archives to look in, in order, and their directories.
struct vpk_file { char *name; uint32_t ofs, size; };
struct vpk { char path[1024]; struct vpk_file *files; int nfiles; };
struct search {
    char dirs[2][1024];  // loose files: the mod's folder, then the game's
    int ndirs;
    struct vpk *vpks;  // the map's own files first (npak of them), then the packs (packs_of's)
    int nvpks, npak;
};

static int by_name(const void *a, const void *b) { return strcasecmp(((const struct vpk_file *)a)->name, ((const struct vpk_file *)b)->name); }

static void vpk_open(struct search *s, const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) return;
    uint8_t tail[9];
    long cnt = 0, ofs = 0, end = 0;
    if (!fseek(f, 0, SEEK_END)) end = ftell(f);
    if (end >= 9 && !fseek(f, -9, SEEK_END) && fread(tail, 1, 9, f) == 9) cnt = (uint32_t)rd32(tail), ofs = (uint32_t)rd32(tail + 4);
    if (cnt <= 0 || ofs <= 0 || ofs > end - 9) {  // the directory lies before the 9-byte tail
        fclose(f);
        return;
    }
    size_t dlen = (size_t)(end - 9 - ofs);
    uint8_t *d = malloc(dlen + 1);
    int ok = d && !fseek(f, ofs, SEEK_SET) && fread(d, 1, dlen, f) == dlen;
    fclose(f);
    if (!ok) {
        free(d);
        return;
    }
    s->vpks = realloc(s->vpks, sizeof *s->vpks * (size_t)(s->nvpks + 1));
    struct vpk *v = &s->vpks[s->nvpks++];
    snprintf(v->path, sizeof v->path, "%s", path);
    v->files = calloc((size_t)cnt, sizeof *v->files);
    v->nfiles = 0;
    for (size_t p = 0; v->nfiles < cnt && p + 4 <= dlen;) {
        int n = rd32(d + p);
        if (n < 0 || p + 4 + (size_t)n + 8 > dlen) break;
        struct vpk_file *e = &v->files[v->nfiles++];
        e->name = strndup((const char *)d + p + 4, (size_t)n);
        e->ofs = (uint32_t)rd32(d + p + 4 + n), e->size = (uint32_t)rd32(d + p + 8 + n);
        p += 4 + (size_t)n + 8;
    }
    free(d);
    qsort(v->files, (size_t)v->nfiles, sizeof *v->files, by_name);
}

// The map's own files (its pakfile lump, 40: a zip archive, stored): the compiler's patched
// materials (maps/<map>/...) among them, read like an archive's.
static void pak_open(struct search *s, const char *bsp_path)
{
    FILE *f = fopen(bsp_path, "rb");
    if (!f) return;
    uint8_t h[8 + 16 * 64];
    int lofs = 0, llen = 0;
    if (fread(h, 1, sizeof h, f) == sizeof h) lofs = rd32(h + 8 + 16 * 40), llen = rd32(h + 12 + 16 * 40);
    uint8_t *d = lofs > 0 && llen >= 22 ? malloc((size_t)llen) : NULL;
    int ok = d && !fseek(f, lofs, SEEK_SET) && fread(d, 1, (size_t)llen, f) == (size_t)llen;
    fclose(f);
    long e = ok ? llen - 22 : -1;
    while (e >= 0 && rd32(d + e) != 0x06054b50) e--;
    if (e < 0) {
        free(d);
        return;
    }
    int cnt = (uint16_t)rd16(d + e + 10);
    long cd = (uint32_t)rd32(d + e + 16);
    s->vpks = realloc(s->vpks, sizeof *s->vpks * (size_t)(s->nvpks + 1));
    struct vpk *v = &s->vpks[s->nvpks++];
    snprintf(v->path, sizeof v->path, "%s", bsp_path);
    v->files = calloc((size_t)cnt + 1, sizeof *v->files);
    v->nfiles = 0;
    for (int i = 0; i < cnt && cd + 46 <= llen && rd32(d + cd) == 0x02014b50; i++) {
        int method = (uint16_t)rd16(d + cd + 10), nl = (uint16_t)rd16(d + cd + 28);
        int xl = (uint16_t)rd16(d + cd + 30), cl = (uint16_t)rd16(d + cd + 32);
        long size = (uint32_t)rd32(d + cd + 20), local = (uint32_t)rd32(d + cd + 42);
        if (cd + 46 + nl > llen || local + 30 > llen) break;
        if (method == 0) {
            long at = local + 30 + (uint16_t)rd16(d + local + 26) + (uint16_t)rd16(d + local + 28);
            struct vpk_file *fe = &v->files[v->nfiles++];
            fe->name = strndup((const char *)d + cd + 46, (size_t)nl);
            fe->ofs = (uint32_t)(lofs + at), fe->size = (uint32_t)size;
        } else {
            fprintf(stderr, "[props] %s: %.*s in its pakfile is compressed (method %d), not read\n", bsp_path, nl,
                    (const char *)d + cd + 46, method);
        }
        cd += 46 + nl + xl + cl;
    }
    free(d);
    qsort(v->files, (size_t)v->nfiles, sizeof *v->files, by_name);
}

static int by_str(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

// A folder's pack*.vpk in name order. Their file lists are read once and kept: the packs do
// not change while the game runs, and each map asks for them several times.
static struct search packs_of(const char *folder)
{
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static struct search known[8];
    static int nknown;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < nknown; i++)
        if (!strcmp(known[i].dirs[0], folder)) {
            struct search r = known[i];
            pthread_mutex_unlock(&lock);
            return r;
        }
    struct search s;
    memset(&s, 0, sizeof s);
    snprintf(s.dirs[0], sizeof s.dirs[0], "%s", folder);
    char **names = NULL;
    int n = 0;
    DIR *dir = opendir(folder);
    for (struct dirent *e; dir && (e = readdir(dir));) {
        size_t l = strlen(e->d_name);
        if (l > 4 && !strncasecmp(e->d_name, "pack", 4) && !strcasecmp(e->d_name + l - 4, ".vpk")) {
            names = realloc(names, sizeof *names * (size_t)(n + 1));
            names[n++] = strdup(e->d_name);
        }
    }
    if (dir) closedir(dir);
    if (n) qsort(names, (size_t)n, sizeof *names, by_str);
    for (int k = 0; k < n; k++) {
        char p[2048];
        snprintf(p, sizeof p, "%s/%s", folder, names[k]);
        vpk_open(&s, p);
        free(names[k]);
    }
    free(names);
    if (nknown < 8) known[nknown++] = s;  // more folders than that: read again each time
    pthread_mutex_unlock(&lock);
    return s;
}

// The mod's folder (the map's maps/ folder's parent) and the game's own (Vampire, beside
// it), with each one's packs.
static void search_open(struct search *s, const char *bsp_path)
{
    memset(s, 0, sizeof *s);
    pak_open(s, bsp_path);
    s->npak = s->nvpks;
    char mod[1024];
    snprintf(mod, sizeof mod, "%s", bsp_path);
    for (int up = 0; up < 2; up++) {
        char *slash = strrchr(mod, '/');
        if (!slash) return;
        *slash = 0;
    }
    snprintf(s->dirs[s->ndirs++], sizeof s->dirs[0], "%s", mod);
    char *slash = strrchr(mod, '/');
    if (slash && strcasecmp(slash + 1, "Vampire"))
        snprintf(s->dirs[s->ndirs++], sizeof s->dirs[0], "%.*s/Vampire", (int)(slash - mod), mod);
    for (int i = 0; i < s->ndirs; i++) {
        struct search packs = packs_of(s->dirs[i]);
        s->vpks = realloc(s->vpks, sizeof *s->vpks * (size_t)(s->nvpks + packs.nvpks + 1));
        if (packs.nvpks) memcpy(s->vpks + s->nvpks, packs.vpks, sizeof *s->vpks * (size_t)packs.nvpks);
        s->nvpks += packs.nvpks;
    }
}

static void search_close(struct search *s)
{
    for (int i = 0; i < s->npak; i++) {
        for (int k = 0; k < s->vpks[i].nfiles; k++) free(s->vpks[i].files[k].name);
        free(s->vpks[i].files);
    }
    free(s->vpks);
}

// A game file by its path (e.g. models/x.phy); NULL when none has it.
static uint8_t *search_read(const struct search *s, const char *name, long *size)
{
    for (int i = 0; i < s->ndirs; i++) {
        char p[2048];
        snprintf(p, sizeof p, "%s/%s", s->dirs[i], name);
        FILE *f = fopen(p, "rb");
        if (!f) continue;
        fseek(f, 0, SEEK_END);
        long n = ftell(f);
        fseek(f, 0, SEEK_SET);
        uint8_t *d = n > 0 ? malloc((size_t)n) : NULL;
        int ok = d && fread(d, 1, (size_t)n, f) == (size_t)n;
        fclose(f);
        if (ok) {
            *size = n;
            return d;
        }
        free(d);
    }
    for (int i = 0; i < s->nvpks; i++) {
        struct vpk_file key = {(char *)name, 0, 0};
        const struct vpk_file *e = bsearch(&key, s->vpks[i].files, (size_t)s->vpks[i].nfiles, sizeof key, by_name);
        if (!e || !e->size) continue;
        FILE *f = fopen(s->vpks[i].path, "rb");
        if (!f) continue;
        uint8_t *d = malloc(e->size);
        int ok = !fseek(f, e->ofs, SEEK_SET) && fread(d, 1, e->size, f) == e->size;
        fclose(f);
        if (ok) {
            *size = e->size;
            return d;
        }
        free(d);
    }
    return NULL;
}

// The mean colour of a model's textures (its first skin), from its .mdl; 0 when none read.
static int mdl_colour(const struct search *s, const uint8_t *m, long mn, float out[3])
{
    if (mn < 0x140 || memcmp(m, "IDST", 4) || rd32(m + 4) != 2531) return 0;
    int nt = rd32(m + 0x124), to = rd32(m + 0x128), nc = rd32(m + 0x12c), co = rd32(m + 0x130);
    int nref = rd32(m + 0x134), so = rd32(m + 0x13c);
    if (nt <= 0 || nc <= 0 || to < 0 || to + 20L * nt > mn || co < 0 || co + 4L * nc > mn || nref <= 0 || so < 0 ||
        so + 2L * nref > mn)
        return 0;
    float sum[3] = {0, 0, 0};
    int got = 0;
    for (int r = 0; r < nref; r++) {
        int t = rd16(m + so + 2 * r);
        if (t < 0 || t >= nt) continue;
        long name = to + 20L * t + rd32(m + to + 20L * t);
        if (name < 0 || name >= mn || !memchr(m + name, 0, (size_t)(mn - name))) continue;
        for (int c = 0; c < nc; c++) {
            long dir = rd32(m + co + 4 * c);
            if (dir < 0 || dir >= mn || !memchr(m + dir, 0, (size_t)(mn - dir))) continue;
            char path[512];
            snprintf(path, sizeof path, "materials/%s%s.vmt", (const char *)m + dir, (const char *)m + name);
            for (char *q = path; *q; q++) *q = *q == '\\' ? '/' : *q;
            long vl = 0;
            uint8_t *vmt = search_read(s, path, &vl);
            if (!vmt) continue;
            // $basetexture's value, quoted or not ($basetexture2 is a blend's second).
            char *v = realloc(vmt, (size_t)vl + 1), *k = v, tex[256] = "";
            v[vl] = 0;
            while ((k = strcasestr(k, "$basetexture"))) {
                k += 12;
                if (!*k || !strchr("\" \t", *k)) continue;  // not $basetexture2, $basetexturetransform
                k += strspn(k, "\" \t");
                size_t l = strcspn(k, "\" \t\r\n");
                if (l && l < sizeof tex) memcpy(tex, k, l), tex[l] = 0;
                break;
            }
            free(v);
            if (!*tex) break;
            snprintf(path, sizeof path, "materials/%s.tth", tex);
            for (char *q = path; *q; q++) *q = *q == '\\' ? '/' : *q;
            long hl = 0;
            uint8_t *h = search_read(s, path, &hl);
            for (long i = 0; h && i + 44 <= hl && i < 256; i++)
                if (!memcmp(h + i, "VTF", 4)) {
                    float c3[3] = {rdf(h + i + 32), rdf(h + i + 36), rdf(h + i + 40)};
                    if (c3[0] >= 0 && c3[0] <= 1 && c3[1] >= 0 && c3[1] <= 1 && c3[2] >= 0 && c3[2] <= 1)
                        for (int a = 0; a < 3; a++) sum[a] += c3[a];
                    got += c3[0] >= 0 && c3[0] <= 1 && c3[1] >= 0 && c3[1] <= 1 && c3[2] >= 0 && c3[2] <= 1;
                    break;
                }
            free(h);
            break;
        }
    }
    if (!got) return 0;
    for (int a = 0; a < 3; a++) out[a] = sum[a] / (float)got;
    return 1;
}

// A model's collision triangles, in the model's own space (inches), appended to *out.
struct tris { float (*t)[3][3]; int n, cap; };
static void add_tri(struct tris *o, const float a[3], const float b[3], const float c[3])
{
    if (o->n == o->cap) o->cap = o->cap ? 2 * o->cap : 256, o->t = realloc(o->t, sizeof *o->t * (size_t)o->cap);
    memcpy(o->t[o->n][0], a, 12), memcpy(o->t[o->n][1], b, 12), memcpy(o->t[o->n][2], c, 12);
    o->n++;
}

// The leaves of an IVP ledge tree: each node is 28 bytes (the right child's offset, 0 for
// a leaf; its ledge's offset; a bounding sphere; box sizes), the left child right after it.
static void ledge_tree(const uint8_t *surf, long len, long node, int depth, struct tris *o)
{
    if (depth > 64 || node < 0 || node + 28 > len) return;
    int right = rd32(surf + node), ledge = rd32(surf + node + 4);
    if (right) {
        ledge_tree(surf, len, node + 28, depth + 1, o);
        ledge_tree(surf, len, node + right, depth + 1, o);
        return;
    }
    long l = node + ledge;
    if (!ledge || l < 0 || l + 16 > len) return;
    // A ledge: its points' offset, the tree node's, flags and size, triangle count; then
    // 16 bytes per triangle: an index word, then three edges, each a start point (16 bits).
    long pts = l + rd32(surf + l);
    int nt = rd16(surf + l + 12);
    if (nt <= 0 || l + 16 + 16L * nt > len || pts < 0) return;
    for (int t = 0; t < nt; t++) {
        float v[3][3];
        int ok = 1;
        for (int e = 0; e < 3; e++) {
            unsigned idx = (unsigned)rd32(surf + l + 16 + 16 * t + 4 + 4 * e) & 0xffff;
            long p = pts + 16L * idx;
            if (p + 12 > len) {
                ok = 0;
                break;
            }
            // Metres to inches; Havok's Y is down and its Z is the engine's Y.
            const float k = 1.0f / 0.0254f;
            v[e][0] = rdf(surf + p) * k, v[e][1] = rdf(surf + p + 8) * k, v[e][2] = -rdf(surf + p + 4) * k;
        }
        if (ok) add_tri(o, v[0], v[1], v[2]);
    }
}

static int phy_tris(const uint8_t *d, long n, struct tris *o)
{
    if (n < 16 || rd32(d) != 16) return 0;
    int solids = rd32(d + 8), before = o->n;
    long p = 16;
    for (int i = 0; i < solids && p + 4 <= n; i++) {
        long len = rd32(d + p);
        const uint8_t *surf = d + p + 4;
        if (len < 48 || p + 4 + len > n) break;
        // The compact surface: mass centre, inertia, radius, size, the ledge tree's
        // offset, then "IVPS".
        if (!memcmp(surf + 44, "IVPS", 4)) ledge_tree(surf, len, rd32(surf + 32), 0, o);
        p += 4 + len;
    }
    return o->n > before;
}

// A model's visible triangles from its .mdl and .dx80.vtx (the first model of each body
// part, LOD 0), in the model's own space.
static int mdl_tris(const uint8_t *m, long mn, const uint8_t *v, long vn, struct tris *o)
{
    if (mn < 0x148 || memcmp(m, "IDST", 4) || rd32(m + 4) != 2531 || vn < 36 || rd32(v) != 107) return 0;
    int before = o->n;
    int nbp = rd32(m + 0x140), bpo = rd32(m + 0x144), vnbp = rd32(v + 28), vbpo = rd32(v + 32);
    for (int b = 0; b < nbp && b < vnbp; b++) {
        long bp = bpo + 16L * b, vbp = vbpo + 8L * b;
        if (bp + 16 > mn || vbp + 8 > vn || rd32(m + bp + 4) < 1 || rd32(v + vbp) < 1) continue;
        long md = bp + rd32(m + bp + 12), vmd = vbp + rd32(v + vbp + 4);
        if (md < 0 || md + 128 + 56 > mn || vmd < 0 || vmd + 8 > vn || rd32(v + vmd) < 1) continue;
        const uint8_t *h = m + md + 128;
        int nmesh = rd32(h + 8), meshofs = rd32(h + 12), nverts = rd32(h + 16), vertofs = rd32(h + 20), format = rd32(h + 28);
        int stride = format == 0 ? 44 : format == 1 ? 12 : format == 2 ? 8 : 0;
        if (!stride || md + vertofs < 0 || md + vertofs + (long)stride * nverts > mn) continue;
        float lo[3], step[3];
        for (int k = 0; k < 3; k++) lo[k] = rdf(h + 32 + 4 * k), step[k] = rdf(h + 44 + 4 * k);
        long lod = vmd + rd32(v + vmd + 4);
        if (lod < 0 || lod + 12 > vn) continue;
        int vnmesh = rd32(v + lod);
        long vmesh = lod + rd32(v + lod + 4);
        for (int e = 0; e < nmesh && e < vnmesh; e++) {
            long me = md + meshofs + 60L * e, ve = vmesh + 8L * e;
            if (me < 0 || me + 16 > mn || ve < 0 || ve + 8 > vn) break;
            int first = rd32(m + me + 12), mcount = rd32(m + me + 8);
            for (int g = 0, ng = rd32(v + ve); g < ng; g++) {
                long sg = ve + rd32(v + ve + 4) + 20L * g;
                if (sg < 0 || sg + 20 > vn) break;
                int nv = (uint16_t)rd16(v + sg), ni = (uint16_t)rd16(v + sg + 2);
                long vt = sg + rd32(v + sg + 8), ix = sg + rd32(v + sg + 12);
                if (vt < 0 || vt + 2L * nv > vn || ix < 0 || ix + 2L * ni > vn) continue;
                for (int t = 0; t + 2 < ni; t += 3) {
                    float p[3][3];
                    int ok = 1;
                    for (int c = 0; c < 3 && ok; c++) {
                        int i = (uint16_t)rd16(v + ix + 2 * (t + c));
                        int id = i < nv ? (uint16_t)rd16(v + vt + 2 * i) : mcount;
                        long at = md + vertofs + (long)stride * (first + id);
                        if (id >= mcount || first + id >= nverts) {
                            ok = 0;
                            break;
                        }
                        for (int k = 0; k < 3; k++)
                            p[c][k] = format == 0 ? rdf(m + at + 12 + 4 * k) : lo[k] + step[k] * (float)(uint16_t)rd16(m + at + 2 * k);
                    }
                    if (ok) add_tri(o, p[0], p[1], p[2]);
                }
            }
        }
    }
    return o->n > before;
}

// A remodelled prop's shape, as the renderer draws it (prop_remodel.c): every mesh of the
// model, build/remodels/<its name without models/ and .mdl, lower case>/<mesh>.msh
// (tools/prop_pack.py: "BLPM", vertex, triangle and original vertex counts, 8 floats per
// vertex, the position first, then 3 u32 per triangle). 0 when the model has none.
static int remodel_tris(const char *model, struct tris *o)
{
    char exe[1024], rel[256];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n)) return 0;
    char *slash = strrchr(exe, '/');
    if (!slash) return 0;
    *slash = 0;  // build/tests
    const char *r = strncasecmp(model, "models/", 7) ? model : model + 7;
    snprintf(rel, sizeof rel, "%s", r);
    for (char *c = rel; *c; c++) *c = (char)tolower((unsigned char)*c);
    char *dot = strrchr(rel, '.');
    if (dot) *dot = 0;
    int before = o->n;
    for (int k = 0;; k++) {
        char path[1400];
        snprintf(path, sizeof path, "%s/../remodels/%s/%d.msh", exe, rel, k);
        FILE *f = fopen(path, "rb");
        if (!f) break;
        uint8_t h[16];
        uint32_t nv = 0, nt = 0;
        float(*v)[8] = NULL;
        uint32_t(*t)[3] = NULL;
        if (fread(h, 1, 16, f) == 16 && !memcmp(h, "BLPM", 4)) {
            memcpy(&nv, h + 4, 4), memcpy(&nt, h + 8, 4);
            // The counts against the file's size before anything is allocated for them.
            fseek(f, 0, SEEK_END);
            long size = ftell(f);
            fseek(f, 16, SEEK_SET);
            if (size < 16 || (uint64_t)nv * sizeof *v + (uint64_t)nt * sizeof *t > (uint64_t)size - 16) nv = nt = 0;
            v = malloc(sizeof *v * ((size_t)nv + 1)), t = malloc(sizeof *t * ((size_t)nt + 1));
            if (!v || !t || fread(v, sizeof *v, nv, f) != nv || fread(t, sizeof *t, nt, f) != nt) nt = 0;
        }
        fclose(f);
        for (uint32_t i = 0; i < nt; i++)
            if (t[i][0] < nv && t[i][1] < nv && t[i][2] < nv) add_tri(o, v[t[i][0]], v[t[i][1]], v[t[i][2]]);
        free(v), free(t);
    }
    return o->n > before;
}

// The Source engine's AngleMatrix: pitch, yaw, roll in degrees.
static void angle_matrix(const float a[3], float m[3][3])
{
    const float r = 3.14159265f / 180.0f;
    float sp = sinf(a[0] * r), cp = cosf(a[0] * r), sy = sinf(a[1] * r), cy = cosf(a[1] * r), sr = sinf(a[2] * r), cr = cosf(a[2] * r);
    m[0][0] = cp * cy, m[1][0] = cp * sy, m[2][0] = -sp;
    m[0][1] = sr * sp * cy - cr * sy, m[1][1] = sr * sp * sy + cr * cy, m[2][1] = sr * cp;
    m[0][2] = cr * sp * cy + sr * sy, m[1][2] = cr * sp * sy - sr * cy, m[2][2] = cr * cp;
}

// visible: each prop by its visible mesh where it has one (the object shadows, which should
// match what is drawn), else as below.
static struct bl_props *props_load(const char *bsp_path, const uint8_t *d, long size, int visible, char *err, int errlen)
{
    int gofs = rd32(d + 8 + 16 * 35), glen = rd32(d + 12 + 16 * 35);
    if (gofs < 0 || glen < 4 || (long)gofs + glen > size) {
        snprintf(err, (size_t)errlen, "no game lump");
        return NULL;
    }
    const uint8_t *sp = NULL;
    long splen = 0;
    int ver = 0;
    for (int i = 0, n = rd32(d + gofs); i < n && 4 + 16L * (i + 1) <= glen; i++) {
        const uint8_t *e = d + gofs + 4 + 16 * i;
        int ofs = rd32(e + 8), len = rd32(e + 12);
        if (memcmp(e, "prps", 4) || ofs < 0 || len < 0 || (long)ofs + len > size) continue;
        sp = d + ofs, splen = len, ver = (uint16_t)rd16(e + 6);
    }
    struct bl_props *out = calloc(1, sizeof *out);
    if (!sp) return out;  // no static props
    if (ver != 4) {
        snprintf(err, (size_t)errlen, "static props lump version %d, not 4", ver);
        free(out);
        return NULL;
    }
    long p = 0;
    int nnames = splen >= 4 ? rd32(sp) : -1;
    p = 4 + 128L * nnames;
    int nleaves = nnames >= 0 && p + 4 <= splen ? rd32(sp + p) : -1;
    p += 4 + 2L * nleaves;
    int n = nnames >= 0 && nleaves >= 0 && p + 4 <= splen ? rd32(sp + p) : -1;
    p += 4;
    if (n < 0 || p + 56L * n > splen) {
        snprintf(err, (size_t)errlen, "static props lump not as expected");
        free(out);
        return NULL;
    }
    // Each model's shapes, read once: its collision model, its visible mesh, its box.
    struct tris *phy = calloc((size_t)nnames + 1, sizeof *phy), *mesh = calloc((size_t)nnames + 1, sizeof *mesh),
                *box = calloc((size_t)nnames + 1, sizeof *box);
    char *tried = calloc((size_t)nnames + 1, 1);
    float(*colour)[3] = calloc((size_t)nnames + 1, sizeof *colour);
    float(*refl)[3] = NULL;
    int *owner = NULL;
    int refl_cap = 0;
    struct search s;
    search_open(&s, bsp_path);
    struct tris all = {0};
    out->nprops = n;
    for (int i = 0; i < n; i++) {
        const uint8_t *q = sp + p + 56 * i;
        int m = (uint16_t)rd16(q + 24), flags = q[31], solid = q[30];
        if (flags & 0x10 || m >= nnames) continue;
        out->nshadow++;
        if (!tried[m]) {
            tried[m] = 1;
            char name[160];
            snprintf(name, sizeof name, "%.128s", (const char *)sp + 4 + 128 * m);
            char *dot = strrchr(name, '.');
            if (dot) {
                strcpy(dot, ".phy");
                long len = 0;
                uint8_t *f = search_read(&s, name, &len);
                if (f) phy_tris(f, len, &phy[m]);
                free(f);
                long ml = 0, vl = 0;
                strcpy(dot, ".mdl");
                uint8_t *md = search_read(&s, name, &ml);
                strcpy(dot, ".dx80.vtx");
                uint8_t *vx = md ? search_read(&s, name, &vl) : NULL;
                // what is drawn: a remodel's shape where the prop has one
                if (vx && !(visible && remodel_tris(name, &mesh[m]))) mdl_tris(md, ml, vx, vl, &mesh[m]);
                if (!md || !mdl_colour(&s, md, ml, colour[m])) colour[m][0] = -1;
                if (md && ml >= 0xcc) {  // the hull: its corners at 0xb4 and 0xc0
                    float lo[3], hi[3];
                    for (int k = 0; k < 3; k++) lo[k] = rdf(md + 0xb4 + 4 * k), hi[k] = rdf(md + 0xc0 + 4 * k);
                    static const int quad[6][4] = {{0, 2, 6, 4}, {1, 5, 7, 3}, {0, 4, 5, 1}, {2, 3, 7, 6}, {0, 1, 3, 2}, {4, 6, 7, 5}};
                    float c[8][3];
                    for (int k = 0; k < 8; k++) c[k][0] = k & 1 ? hi[0] : lo[0], c[k][1] = k & 2 ? hi[1] : lo[1], c[k][2] = k & 4 ? hi[2] : lo[2];
                    if (hi[0] > lo[0] && hi[1] > lo[1] && hi[2] > lo[2])
                        for (int k = 0; k < 6; k++) add_tri(&box[m], c[quad[k][0]], c[quad[k][1]], c[quad[k][2]]), add_tri(&box[m], c[quad[k][0]], c[quad[k][2]], c[quad[k][3]]);
                }
                free(md), free(vx);
            }
        }
        // A box prop (solid 3) by its box, which the 2004 bake shows: the stage light's own
        // spot sits inside the model's box, open at its lens, and comes out blocked. Others
        // by their collision model, or by their visible mesh when they have none.
        struct tris *model = visible && mesh[m].n ? &mesh[m] : solid == 3 ? &box[m] : phy[m].n ? &phy[m] : &mesh[m];
        if (!model->n) continue;
        out->nfound++;
        out->nbox += model == &box[m], out->nmesh += model == &mesh[m];
        out->ncolour += colour[m][0] >= 0;
        float o[3] = {rdf(q), rdf(q + 4), rdf(q + 8)}, a[3] = {rdf(q + 12), rdf(q + 16), rdf(q + 20)}, r[3][3];
        angle_matrix(a, r);
        for (int t = 0; t < model->n; t++) {
            float v[3][3];
            for (int c = 0; c < 3; c++)
                for (int k = 0; k < 3; k++) {
                    const float *l = model->t[t][c];
                    v[c][k] = o[k] + r[k][0] * l[0] + r[k][1] * l[1] + r[k][2] * l[2];
                }
            add_tri(&all, v[0], v[1], v[2]);
            if (refl_cap < all.cap)
                refl_cap = all.cap, refl = realloc(refl, sizeof *refl * (size_t)refl_cap), owner = realloc(owner, sizeof *owner * (size_t)refl_cap);
            memcpy(refl[all.n - 1], colour[m], 12);
            owner[all.n - 1] = i;
        }
    }
    for (int i = 0; i < nnames; i++) free(phy[i].t), free(mesh[i].t), free(box[i].t);
    free(phy), free(mesh), free(box), free(tried), free(colour);
    search_close(&s);
    out->tris = all.t, out->refl = refl, out->owner = owner, out->ntris = all.n;
    return out;
}

struct bl_props *bl_props_load(const char *bsp_path, const uint8_t *d, long size, char *err, int errlen)
{
    return props_load(bsp_path, d, size, 0, err, errlen);
}

struct bl_props *bl_props_load_visible(const char *bsp_path, const uint8_t *d, long size, char *err, int errlen)
{
    return props_load(bsp_path, d, size, 1, err, errlen);
}

void bl_props_free(struct bl_props *p)
{
    if (!p) return;
    free(p->tris), free(p->refl), free(p->owner);
    free(p);
}

// Whether a .vmt (its text) sets key to something other than 0.
static int vmt_set(const char *v, const char *key)
{
    size_t kl = strlen(key);
    for (const char *k = v; (k = strcasestr(k, key)); k += kl) {
        const char *e = k + kl;
        if (*e == '"') e++;
        if (!*e || !strchr(" \t", *e)) continue;  // a longer key
        e += strspn(e, "\" \t");
        return *e && *e != '0';
    }
    return 0;
}

// A .vmt's $basetexture (not $basetexture2 or $basetexturetransform), quoted or not, into
// out (128 bytes); "" when none.
static void vmt_texture(const char *v, char *out)
{
    out[0] = 0;
    for (const char *k = v; (k = strcasestr(k, "$basetexture"));) {
        k += 12;
        if (!*k || !strchr("\" \t", *k)) continue;
        k += strspn(k, "\" \t");
        size_t l = strcspn(k, "\" \t\r\n");
        if (l && l < 128) memcpy(out, k, l), out[l] = 0;
        for (char *q = out; *q; q++) *q = *q == '\\' ? '/' : (char)tolower((unsigned char)*q);
        return;
    }
}

void bl_materials_see_through(const char *bsp_path, const char *const *names, int n, uint8_t *out, char (*base)[128])
{
    struct search s;
    search_open(&s, bsp_path);
    for (int i = 0; i < n; i++) {
        char path[512];
        snprintf(path, sizeof path, "materials/%s.vmt", names[i]);
        out[i] = 0;
        if (base) base[i][0] = 0;
        // A patch material (the map's own copies, maps/<map>/...) includes the one it patches.
        for (int depth = 0; depth < 2 && !out[i]; depth++) {
            for (char *q = path; *q; q++) *q = *q == '\\' ? '/' : *q;
            long vl = 0;
            uint8_t *vmt = search_read(&s, path, &vl);
            if (!vmt) break;
            char *v = realloc(vmt, (size_t)vl + 1);
            v[vl] = 0;
            out[i] = vmt_set(v, "$alphatest") || vmt_set(v, "$translucent");
            // A glowing one: drawn unlit (2), or lit from within where its texture's alpha
            // says (4); and its texture.
            const char *sh = v + strspn(v, "\" \t\r\n");
            if (!strncasecmp(sh, "unlitgeneric", 12)) out[i] |= 2;
            else if (vmt_set(v, "$selfillum")) out[i] |= 4;
            if (base && !base[i][0]) vmt_texture(v, base[i]);
            char *k = strcasestr(v, "\"include\"");
            if (k) {
                k += 9;
                k += strspn(k, "\" \t");
                size_t l = strcspn(k, "\"\r\n");
                snprintf(path, sizeof path, "%.*s", (int)l, k);
            }
            free(v);
            if (!k) break;
        }
    }
    search_close(&s);
}

// --- the glowing parts of the props (bl_props_glow) ------------------------------------------

struct glow_list { struct bl_glow g; int cap; };
static void glow_add(struct glow_list *o, const float p[3][3], const float uv[3][2], int kind, int tex)
{
    if (o->g.ntris == o->cap) {
        o->cap = o->cap ? 2 * o->cap : 256;
        o->g.tris = realloc(o->g.tris, sizeof *o->g.tris * (size_t)o->cap);
        o->g.uv = realloc(o->g.uv, sizeof *o->g.uv * (size_t)o->cap);
        o->g.kind = realloc(o->g.kind, (size_t)o->cap);
        o->g.tex = realloc(o->g.tex, sizeof *o->g.tex * (size_t)o->cap);
    }
    int n = o->g.ntris++;
    memcpy(o->g.tris[n], p, sizeof *o->g.tris), memcpy(o->g.uv[n], uv, sizeof *o->g.uv);
    o->g.kind[n] = (uint8_t)kind, o->g.tex[n] = (uint16_t)tex;
}

// A model's texture `name` as the game finds it (the first of its texture folders holding
// the material): how it glows (0 not, 1 whole, 2 by its alpha) and its texture's number in
// o's textures (added if new).
static int glow_material(const struct search *s, const uint8_t *m, long mn, const char *name, struct glow_list *o, int *tex)
{
    int nc = rd32(m + 0x12c), co = rd32(m + 0x130);
    if (nc <= 0 || co < 0 || co + 4L * nc > mn) return 0;
    for (int c = 0; c < nc; c++) {
        long dir = rd32(m + co + 4 * c);
        if (dir < 0 || dir >= mn || !memchr(m + dir, 0, (size_t)(mn - dir))) continue;
        char path[512];
        snprintf(path, sizeof path, "materials/%s%s.vmt", (const char *)m + dir, name);
        for (char *q = path; *q; q++) *q = *q == '\\' ? '/' : *q;
        long vl = 0;
        uint8_t *vmt = search_read(s, path, &vl);
        if (!vmt) continue;
        char *v = realloc(vmt, (size_t)vl + 1), base[128];
        v[vl] = 0;
        const char *sh = v + strspn(v, "\" \t\r\n");
        int kind = !strncasecmp(sh, "unlitgeneric", 12) ? 1 : vmt_set(v, "$selfillum") ? 2 : 0;
        vmt_texture(v, base);
        free(v);
        if (!kind || !base[0]) return 0;
        char full[160];
        snprintf(full, sizeof full, "materials/%s", base);
        *tex = bl_glow_texture(&o->g, full);
        return kind;
    }
    return 0;
}

// A model's glowing triangles from its .mdl and .dx80.vtx (the first model of each body
// part, LOD 0), in the model's own space, into o (mdl_extract.py has the layout).
static void mdl_glow(const struct search *s, const uint8_t *m, long mn, const uint8_t *v, long vn, struct glow_list *o)
{
    if (mn < 0x148 || memcmp(m, "IDST", 4) || rd32(m + 4) != 2531 || vn < 36 || rd32(v) != 107) return;
    int nt = rd32(m + 0x124), to = rd32(m + 0x128), nref = rd32(m + 0x134), so = rd32(m + 0x13c);
    if (nt <= 0 || to < 0 || to + 20L * nt > mn || nref <= 0 || so < 0 || so + 2L * nref > mn) return;
    int nbp = rd32(m + 0x140), bpo = rd32(m + 0x144), vnbp = rd32(v + 28), vbpo = rd32(v + 32);
    for (int b = 0; b < nbp && b < vnbp; b++) {
        long bp = bpo + 16L * b, vbp = vbpo + 8L * b;
        if (bp + 16 > mn || vbp + 8 > vn || rd32(m + bp + 4) < 1 || rd32(v + vbp) < 1) continue;
        long md = bp + rd32(m + bp + 12), vmd = vbp + rd32(v + vbp + 4);
        if (md < 0 || md + 128 + 56 > mn || vmd < 0 || vmd + 8 > vn || rd32(v + vmd) < 1) continue;
        const uint8_t *h = m + md + 128;
        int nmesh = rd32(h + 8), meshofs = rd32(h + 12), nverts = rd32(h + 16), vertofs = rd32(h + 20), format = rd32(h + 28);
        int stride = format == 0 ? 44 : format == 1 ? 12 : 8;
        if (md + vertofs < 0 || md + vertofs + (long)stride * nverts > mn) continue;
        float lo[3], step[3];
        for (int k = 0; k < 3; k++) lo[k] = rdf(h + 32 + 4 * k), step[k] = rdf(h + 44 + 4 * k);
        long lod = vmd + rd32(v + vmd + 4);
        if (lod < 0 || lod + 12 > vn) continue;
        int vnmesh = rd32(v + lod);
        long vmesh = lod + rd32(v + lod + 4);
        for (int e = 0; e < nmesh && e < vnmesh; e++) {
            long me = md + meshofs + 60L * e, ve = vmesh + 8L * e;
            if (me < 0 || me + 16 > mn || ve < 0 || ve + 8 > vn) break;
            int mat = rd32(m + me), first = rd32(m + me + 12), mcount = rd32(m + me + 8);
            if (mat < 0 || mat >= nref) continue;
            int ti = rd16(m + so + 2 * mat);
            if (ti < 0 || ti >= nt) continue;
            long name = to + 20L * ti + rd32(m + to + 20L * ti);
            if (name < 0 || name >= mn || !memchr(m + name, 0, (size_t)(mn - name))) continue;
            int tex = 0, kind = glow_material(s, m, mn, (const char *)m + name, o, &tex);
            if (!kind) continue;
            for (int g = 0, ng = rd32(v + ve); g < ng; g++) {
                long sg = ve + rd32(v + ve + 4) + 20L * g;
                if (sg < 0 || sg + 20 > vn) break;
                int nv = (uint16_t)rd16(v + sg), ni = (uint16_t)rd16(v + sg + 2), flags = v[sg + 6];
                long vt = sg + rd32(v + sg + 8), ix = sg + rd32(v + sg + 12);
                int rec = flags & 0x10 ? 2 : flags & 0x08 ? 12 : 0, at_id = flags & 0x10 ? 0 : 10;
                if (!rec || vt < 0 || vt + (long)rec * nv > vn || ix < 0 || ix + 2L * ni > vn) continue;
                for (int t = 0; t + 2 < ni; t += 3) {
                    float p[3][3], uv[3][2];
                    int ok = 1;
                    for (int c = 0; c < 3 && ok; c++) {
                        int i = (uint16_t)rd16(v + ix + 2 * (t + c));
                        int id = i < nv ? (uint16_t)rd16(v + vt + (long)rec * i + at_id) : mcount;
                        if (id >= mcount || first + id >= nverts) {
                            ok = 0;
                            break;
                        }
                        const uint8_t *x = m + md + vertofs + (long)stride * (first + id);
                        for (int k = 0; k < 3; k++)
                            p[c][k] = format == 0 ? rdf(x + 12 + 4 * k)
                                    : format == 1 ? lo[k] + step[k] * (float)(uint16_t)rd16(x + 2 * k)
                                                  : lo[k] + step[k] * (float)x[k] / 255.0f;
                        int uvo = format == 0 ? 36 : format == 1 ? 8 : 4;
                        for (int k = 0; k < 2; k++)
                            uv[c][k] = format == 0 ? rdf(x + uvo + 4 * k) : (float)(uint16_t)rd16(x + uvo + 2 * k) / 65535.0f;
                    }
                    if (ok) glow_add(o, p, uv, kind, tex);
                }
            }
        }
    }
}

struct bl_glow *bl_props_glow(const char *bsp_path, const uint8_t *d, long size)
{
    int gofs = rd32(d + 8 + 16 * 35), glen = rd32(d + 12 + 16 * 35);
    if (gofs < 0 || glen < 4 || (long)gofs + glen > size) return NULL;
    const uint8_t *sp = NULL;
    long splen = 0;
    int ver = 0;
    for (int i = 0, n = rd32(d + gofs); i < n && 4 + 16L * (i + 1) <= glen; i++) {
        const uint8_t *e = d + gofs + 4 + 16 * i;
        int ofs = rd32(e + 8), len = rd32(e + 12);
        if (memcmp(e, "prps", 4) || ofs < 0 || len < 0 || (long)ofs + len > size) continue;
        sp = d + ofs, splen = len, ver = (uint16_t)rd16(e + 6);
    }
    struct glow_list all = {0};
    if (!sp) return calloc(1, sizeof(struct bl_glow));
    if (ver != 4) return NULL;
    int nnames = splen >= 4 ? rd32(sp) : -1;
    long p = 4 + 128L * nnames;
    int nleaves = nnames >= 0 && p + 4 <= splen ? rd32(sp + p) : -1;
    p += 4 + 2L * nleaves;
    int n = nnames >= 0 && nleaves >= 0 && p + 4 <= splen ? rd32(sp + p) : -1;
    p += 4;
    if (n < 0 || p + 56L * n > splen) return NULL;
    // Each model's glowing triangles, read once, in its own space.
    struct glow_list *model = calloc((size_t)nnames + 1, sizeof *model);
    char *tried = calloc((size_t)nnames + 1, 1);
    struct search s;
    search_open(&s, bsp_path);
    for (int i = 0; i < n; i++) {
        const uint8_t *q = sp + p + 56 * i;
        int m = (uint16_t)rd16(q + 24);
        if (m >= nnames) continue;
        if (!tried[m]) {
            tried[m] = 1;
            char name[160];
            snprintf(name, sizeof name, "%.128s", (const char *)sp + 4 + 128 * m);
            char *dot = strrchr(name, '.');
            if (dot) {
                long ml = 0, vl = 0;
                strcpy(dot, ".mdl");
                uint8_t *md = search_read(&s, name, &ml);
                strcpy(dot, ".dx80.vtx");
                uint8_t *vx = md ? search_read(&s, name, &vl) : NULL;
                // into the shared texture list: a model's own list starts as all's
                model[m].g.textures = all.g.textures, model[m].g.ntextures = all.g.ntextures;
                if (vx) mdl_glow(&s, md, ml, vx, vl, &model[m]);
                all.g.textures = model[m].g.textures, all.g.ntextures = model[m].g.ntextures;
                model[m].g.textures = NULL;
                free(md), free(vx);
            }
        }
        const struct bl_glow *g = &model[m].g;
        if (!g->ntris) continue;
        float o[3] = {rdf(q), rdf(q + 4), rdf(q + 8)}, a[3] = {rdf(q + 12), rdf(q + 16), rdf(q + 20)}, r[3][3];
        angle_matrix(a, r);
        for (int t = 0; t < g->ntris; t++) {
            float w[3][3];
            for (int c = 0; c < 3; c++)
                for (int k = 0; k < 3; k++) {
                    const float *l = g->tris[t][c];
                    w[c][k] = o[k] + r[k][0] * l[0] + r[k][1] * l[1] + r[k][2] * l[2];
                }
            glow_add(&all, w, (const float(*)[2])g->uv[t], g->kind[t], g->tex[t]);
        }
    }
    for (int i = 0; i < nnames; i++) free(model[i].g.tris), free(model[i].g.uv), free(model[i].g.kind), free(model[i].g.tex);
    free(model), free(tried);
    search_close(&s);
    struct bl_glow *out = malloc(sizeof *out);
    *out = all.g;
    return out;
}

int bl_glow_texture(struct bl_glow *g, const char *name)
{
    char n[128];
    int l = 0;
    for (const char *c = name; *c && l < 127; c++)
        if (!(*c == '/' && l && n[l - 1] == '/')) n[l++] = (char)tolower((unsigned char)(*c == '\\' ? '/' : *c));
    n[l] = 0;
    for (int k = 0; k < g->ntextures; k++)
        if (!strcmp(g->textures[k], n)) return k;
    g->textures = realloc(g->textures, sizeof *g->textures * (size_t)(g->ntextures + 1));
    memcpy(g->textures[g->ntextures], n, sizeof n);
    return g->ntextures++;
}

void bl_glow_free(struct bl_glow *g)
{
    if (!g) return;
    free(g->tris), free(g->uv), free(g->kind), free(g->tex), free(g->textures), free(g->small), free(g->read);
    free(g);
}

// --- small copies of textures (bl_textures_small) ------------------------------------------

// A DXT block's colours (its last 8 bytes) into px (16 RGBA, row by row).
static void dxt_block(const uint8_t *b, uint8_t px[16][4])
{
    int c0 = b[0] | b[1] << 8, c1 = b[2] | b[3] << 8, p[4][4];
    for (int k = 0; k < 2; k++) {
        int c = k ? c1 : c0;
        p[k][0] = (c >> 11 & 31) * 255 / 31, p[k][1] = (c >> 5 & 63) * 255 / 63, p[k][2] = (c & 31) * 255 / 31, p[k][3] = 255;
    }
    for (int j = 0; j < 3; j++) {
        p[2][j] = c0 > c1 ? (2 * p[0][j] + p[1][j]) / 3 : (p[0][j] + p[1][j]) / 2;
        p[3][j] = c0 > c1 ? (p[0][j] + 2 * p[1][j]) / 3 : 0;
    }
    p[2][3] = 255, p[3][3] = c0 > c1 ? 255 : 0;
    uint32_t bits = (uint32_t)b[4] | (uint32_t)b[5] << 8 | (uint32_t)b[6] << 16 | (uint32_t)b[7] << 24;
    for (int i = 0; i < 16; i++)
        for (int j = 0; j < 4; j++) px[i][j] = (uint8_t)p[bits >> (2 * i) & 3][j];
}

// A texture's top level (VTF format fmt: 0 RGBA8888, 1 ABGR8888, 2 RGB888, 3 BGR888,
// 12 BGRA8888, 13 DXT1, 14 DXT3, 15 DXT5) as RGBA; NULL for others.
static uint8_t *decode_level(const uint8_t *d, int w, int h, int fmt)
{
    uint8_t *o = malloc((size_t)w * h * 4);
    if (fmt == 0 || fmt == 1 || fmt == 12 || fmt == 2 || fmt == 3) {
        int bpp = fmt == 2 || fmt == 3 ? 3 : 4;
        for (long i = 0; i < (long)w * h; i++) {
            const uint8_t *x = d + bpp * i;
            uint8_t *y = o + 4 * i;
            if (fmt == 0) memcpy(y, x, 4);
            else if (fmt == 1) y[0] = x[3], y[1] = x[2], y[2] = x[1], y[3] = x[0];
            else if (fmt == 12) y[0] = x[2], y[1] = x[1], y[2] = x[0], y[3] = x[3];
            else if (fmt == 2) y[0] = x[0], y[1] = x[1], y[2] = x[2], y[3] = 255;
            else y[0] = x[2], y[1] = x[1], y[2] = x[0], y[3] = 255;
        }
        return o;
    }
    if (fmt < 13 || fmt > 15) return free(o), NULL;
    int bw = (w + 3) / 4, bh = (h + 3) / 4, size = fmt == 13 ? 8 : 16;
    for (int by = 0; by < bh; by++)
        for (int bx = 0; bx < bw; bx++) {
            const uint8_t *b = d + (long)size * (by * bw + bx);
            uint8_t px[16][4];
            dxt_block(b + size - 8, px);
            if (fmt == 14)
                for (int i = 0; i < 16; i++) px[i][3] = (uint8_t)((b[i / 2] >> (4 * (i % 2)) & 15) * 17);
            else if (fmt == 15) {
                int a[8] = {b[0], b[1]};
                for (int k = 2; k < 8; k++) a[k] = a[0] > a[1] ? ((8 - k) * a[0] + (k - 1) * a[1]) / 7 : k < 6 ? ((6 - k) * a[0] + (k - 1) * a[1]) / 5 : k == 6 ? 0 : 255;
                uint64_t bits = 0;
                for (int k = 0; k < 6; k++) bits |= (uint64_t)b[2 + k] << (8 * k);
                for (int i = 0; i < 16; i++) px[i][3] = (uint8_t)a[bits >> (3 * i) & 7];
            }
            for (int i = 0; i < 16; i++) {
                int x = 4 * bx + i % 4, y = 4 * by + i / 4;
                if (x < w && y < h) memcpy(o + 4 * ((long)y * w + x), px[i], 4);
            }
        }
    return o;
}

static long level_size(int w, int h, int fmt)
{
    if (fmt >= 13 && fmt <= 15) return (long)((w + 3) / 4) * ((h + 3) / 4) * (fmt == 13 ? 8 : 16);
    return (long)w * h * (fmt == 2 || fmt == 3 ? 3 : 4);
}

void bl_glow_read(struct bl_glow *g, const char *bsp_path)
{
    int n = g->ntextures;
    const char (*names)[128] = (const char(*)[128])g->textures;
    uint8_t (*out)[BL_SMALL_TEX * BL_SMALL_TEX * 4] = g->small = calloc((size_t)n + 1, sizeof *g->small);
    uint8_t *ok = g->read = calloc((size_t)n + 1, 1);
    struct search s;
    search_open(&s, bsp_path);
    for (int i = 0; i < n; i++) {
        ok[i] = 0;
        char path[160];
        long hl = 0, zl = 0;
        snprintf(path, sizeof path, "%s.tth", names[i]);
        uint8_t *th = search_read(&s, path, &hl);
        snprintf(path, sizeof path, "%s.ttz", names[i]);
        uint8_t *tz = th ? search_read(&s, path, &zl) : NULL;
        const uint8_t *v = NULL;
        for (long k = 0; th && k + 64 <= hl && k < 256 && !v; k++)
            if (!memcmp(th + k, "VTF", 4)) v = th + k;
        int w = v ? (uint16_t)rd16(v + 16) : 0, h = v ? (uint16_t)rd16(v + 18) : 0, fmt = v ? rd32(v + 52) : -1;
        long need = w > 0 && h > 0 ? level_size(w, h, fmt) : 0;
        // Its levels, raw deflate after 2 bytes (some end with a wrong checksum), the top one last.
        uint8_t *data = NULL;
        long got = 0;
        if (tz && zl > 2 && need > 0) {
            z_stream z = {0};
            long cap = 4 * need / 3 + 4096;
            data = malloc((size_t)cap);
            if (inflateInit2(&z, -15) == Z_OK) {
                z.next_in = tz + 2, z.avail_in = (uInt)(zl - 2);
                for (;;) {
                    if (got == cap) cap *= 2, data = realloc(data, (size_t)cap);
                    z.next_out = data + got, z.avail_out = (uInt)(cap - got);
                    int r = inflate(&z, Z_NO_FLUSH);
                    got = cap - z.avail_out;
                    if (r != Z_OK) break;
                }
                inflateEnd(&z);
            }
        }
        uint8_t *px = data && got >= need ? decode_level(data + got - need, w, h, fmt) : NULL;
        if (px) {
            // averaged down (or repeated up) to the small size
            const int S = BL_SMALL_TEX;
            for (int y = 0; y < S; y++)
                for (int x = 0; x < S; x++) {
                    int x0 = x * w / S, x1 = (x + 1) * w / S, y0 = y * h / S, y1 = (y + 1) * h / S;
                    if (x1 <= x0) x1 = x0 + 1;
                    if (y1 <= y0) y1 = y0 + 1;
                    unsigned sum[4] = {0, 0, 0, 0}, c = 0;
                    for (int yy = y0; yy < y1; yy++)
                        for (int xx = x0; xx < x1; xx++, c++)
                            for (int k = 0; k < 4; k++) sum[k] += px[4 * ((long)yy * w + xx) + k];
                    for (int k = 0; k < 4; k++) out[i][4 * (y * S + x) + k] = (uint8_t)(sum[k] / c);
                }
            ok[i] = 1;
        }
        free(px), free(data), free(th), free(tz);
    }
    search_close(&s);
}
