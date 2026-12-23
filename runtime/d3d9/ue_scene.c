#include "ue_scene.h"

#include <CommonCrypto/CommonDigest.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <unistd.h>

#include "bl_bsp.h"
#include "bl_engine_lights.h"

#define MAX_BONES 256
#define MAX_RUNS 512
#define MAX_NOTES 8192
#define MAX_MATS 65536
#define MAX_CANDIDATES 32
#define LODS 8

struct strip {
    uint64_t key;
    uint32_t ntris, model, lod, mat;  // mat: the hash of its material's name (mat_name)
    float check[3];
    char name[32];  // its material's name
    uint32_t first, nslots;  // into slot_bone: (slot, bone) pairs
};

static struct strip *strips;
static size_t nstrips;
static uint16_t (*slot_bone)[2];
static uint16_t (*per_lod)[LODS];  // per model: its strips at each level of detail
static uint32_t *sizes;  // the strips' triangle counts, sorted
static size_t nsizes;
static char (*names)[128];  // models.txt
static size_t nnames;
static int loaded;
static char dir[1024];  // build/

// The map's static props: model and origin.
struct static_prop { uint32_t model; float origin[3]; };
static struct static_prop *statics;
static size_t nstatics;
static char map_name[64];

// This frame's strips drawn, each with the matrices in its slots, put together into runs: the
// strips of one model drawn (a person, a car), told by the bones they share. A strip can be
// part of several models (models that share a body list the same strips); a run's models
// are those that have every strip of it.
struct note {
    uint32_t entry;   // the draw as ue_scene_strip gave it (a line it matches, UE_STRIP_TEXTURED)
    uint32_t mat;     // its slots' matrices, in frame_mats from slot 0
    uint32_t next;    // the run's next note, or UINT32_MAX
    uint64_t slots;   // the slots all its lines load
};
struct run {
    uint32_t nmodels, models[MAX_CANDIDATES];
    uint32_t first, last;  // its notes
    float at[3];           // where its first strip's first bone is
};
static struct note notes[MAX_NOTES];
static uint32_t nnotes;
static struct run runs[MAX_RUNS];
static uint32_t nruns;
static float frame_mats[MAX_MATS][12];
static uint32_t nmats;
// The matrices noted this frame (by their bits), each with its run: a strip with a matrix
// already noted is of that run's model, the same bone.
#define MAT_TABLE 32768
static struct { uint32_t gen, mat, run; } mat_table[MAT_TABLE];
static uint32_t mat_gen = 1;

// A model put together for Unreal.
struct model {
    uint32_t id, bones;
    uint32_t set[8];
    float m[MAX_BONES][12];
};

// The brush entities' corners, in their own space (to an eighth of a unit), sorted, and
// where each entity stands at rest.
struct corner { int32_t q[3]; uint32_t model; };
static struct corner *corners;
static size_t ncorners;
static float (*rest)[3];
static int nrest;
static struct ue_scene_brush frame_brushes[UE_SCENE_BRUSHES];
static uint32_t nbrushes;
static uint8_t *seen;  // per model of models.txt: logged as seen on this map

static int by_key(const void *a, const void *b)
{
    const struct strip *x = a, *y = b;
    if (x->key != y->key) return x->key < y->key ? -1 : 1;
    return x->ntris < y->ntris ? -1 : x->ntris > y->ntris;
}

// A material's name as the index has it: the file name of its texture, lower case (FNV-1a).
static uint32_t mat_name(const char *s)
{
    const char *slash = strrchr(s, '/');
    uint32_t h = 2166136261u;
    for (s = slash ? slash + 1 : s; *s; s++) h = (h ^ (uint8_t)(*s == ' ' ? '_' : tolower((uint8_t)*s))) * 16777619u;
    return h;
}

static int by_u32(const void *a, const void *b)
{
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

static void load(void)
{
    loaded = 1;
    char exe[1024];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n)) return;
    char *slash = strrchr(exe, '/');
    if (!slash) return;
    *slash = 0;  // build/tests
    snprintf(dir, sizeof dir, "%s/..", exe);
    char path[1100];
    snprintf(path, sizeof path, "%s/ue_scene/models.txt", dir);
    FILE *f = fopen(path, "r");
    if (!f) {
        fprintf(stderr, "[ue] scene: no %s (tools/ue_models.py makes it): no models for Unreal\n", path);
        return;
    }
    size_t cap = 0;
    char line[512];
    while (fgets(line, sizeof line, f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (nnames == cap) names = realloc(names, sizeof *names * (cap = cap ? cap * 2 : 1024));
        snprintf(names[nnames++], sizeof *names, "%s", line);
    }
    fclose(f);
    snprintf(path, sizeof path, "%s/ue_scene/index.txt", dir);
    if (!(f = fopen(path, "r"))) return;
    size_t scap = 0, bcap = 0, nb = 0;
    char slots[2048], mat[256];
    struct strip s;
    while (fscanf(f, "%16llx %u %u %u %f %f %f %255s %2047s", (unsigned long long *)&s.key, &s.ntris, &s.model, &s.lod,
                  &s.check[0], &s.check[1], &s.check[2], mat, slots) == 9) {
        s.mat = mat_name(mat);
        snprintf(s.name, sizeof s.name, "%s", mat);
        s.first = (uint32_t)nb, s.nslots = 0;
        for (char *p = slots; *p;) {
            unsigned a, b;
            int used;
            if (sscanf(p, "%u:%u%n", &a, &b, &used) != 2) break;
            if (nb == bcap) slot_bone = realloc(slot_bone, sizeof *slot_bone * (bcap = bcap ? bcap * 2 : 4096));
            slot_bone[nb][0] = (uint16_t)a, slot_bone[nb][1] = (uint16_t)b;
            nb++, s.nslots++;
            p += used;
            if (*p == ',') p++;
        }
        if (s.model >= nnames) continue;
        if (nstrips == scap) strips = realloc(strips, sizeof *strips * (scap = scap ? scap * 2 : 4096));
        strips[nstrips++] = s;
    }
    fclose(f);
    per_lod = calloc(nnames ? nnames : 1, sizeof *per_lod);
    for (size_t i = 0; i < nstrips; i++) per_lod[strips[i].model][strips[i].lod < LODS ? strips[i].lod : LODS - 1]++;
    // Sorted by key, the slots stay where they are.
    qsort(strips, nstrips, sizeof *strips, by_key);
    sizes = malloc(sizeof *sizes * (nstrips ? nstrips : 1));
    for (size_t i = 0; i < nstrips; i++) sizes[i] = strips[i].ntris;
    qsort(sizes, nstrips, sizeof *sizes, by_u32);
    for (size_t i = 0; i < nstrips; i++)
        if (!nsizes || sizes[nsizes - 1] != sizes[i]) sizes[nsizes++] = sizes[i];
    seen = calloc(nnames ? nnames : 1, 1);
    fprintf(stderr, "[ue] scene: %zu strips of %zu models\n", nstrips, nnames);
}

int ue_scene_listed(uint32_t ntris)
{
    if (!loaded) load();
    return nsizes && bsearch(&ntris, sizes, nsizes, sizeof *sizes, by_u32);
}

int ue_scene_strip(const struct prop_in *in, const char *texture)
{
    if (!loaded) load();
    const struct prop_elem *pe = NULL;
    for (int i = 0; i < in->nel; i++)
        if (in->el[i].usage == 0 && in->el[i].index == 0 && in->el[i].type == 2) pe = &in->el[i];  // float3 position
    if (!pe || !in->data[pe->stream]) return -1;
    uint32_t low = UINT32_MAX;
    for (uint32_t i = 0; i < in->ntris * 3; i++) {
        if (in->idx[i] >= in->nverts[pe->stream]) return -1;
        low = in->idx[i] < low ? in->idx[i] : low;
    }
    CC_SHA1_CTX c;
    CC_SHA1_Init(&c);
    for (uint32_t i = 0; i < in->ntris * 3; i++) {
        uint32_t x = in->idx[i] - low;
        CC_SHA1_Update(&c, &x, 4);
    }
    uint8_t d[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(d, &c);
    struct strip k = {.ntris = in->ntris};
    for (int i = 0; i < 8; i++) k.key = k.key << 8 | d[i];
    struct strip *e = bsearch(&k, strips, nstrips, sizeof *strips, by_key);
    if (!e) return -1;
    while (e > strips && e[-1].key == k.key && e[-1].ntris == k.ntris) e--;
    const float *p = (const float *)(in->data[pe->stream] + (size_t)low * in->stride[pe->stream] + pe->offset);
    // The first line at its check point; one whose material is the texture drawn, if any.
    int first = -1;
    uint32_t tex = texture ? mat_name(texture) : 0;
    for (; e < strips + nstrips && e->key == k.key && e->ntris == k.ntris; e++)
        if (fabsf(p[0] - e->check[0]) <= 0.01f && fabsf(p[1] - e->check[1]) <= 0.01f && fabsf(p[2] - e->check[2]) <= 0.01f) {
            if (texture && e->mat == tex) return (int)(e - strips) | UE_STRIP_TEXTURED;
            if (first < 0) first = (int)(e - strips);
        }
    return first;
}

int ue_scene_dynamic_strip(const struct prop_in *in, const char *texture)
{
    if (!loaded) load();
    if (!texture || in->ntris < 8) return -1;  // not a sprite's two triangles, of a texture the index may name
    uint32_t low = UINT32_MAX;
    for (uint32_t i = 0; i < in->ntris * 3; i++) low = in->idx[i] < low ? in->idx[i] : low;
    CC_SHA1_CTX c;
    CC_SHA1_Init(&c);
    for (uint32_t i = 0; i < in->ntris * 3; i++) {
        uint32_t x = in->idx[i] - low;
        CC_SHA1_Update(&c, &x, 4);
    }
    uint8_t d[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(d, &c);
    struct strip k = {.ntris = in->ntris};
    for (int i = 0; i < 8; i++) k.key = k.key << 8 | d[i];
    struct strip *e = bsearch(&k, strips, nstrips, sizeof *strips, by_key);
    if (!e) return -1;
    while (e > strips && e[-1].key == k.key && e[-1].ntris == k.ntris) e--;
    uint32_t tex = mat_name(texture);
    for (; e < strips + nstrips && e->key == k.key && e->ntris == k.ntris; e++)
        if (e->mat == tex) return (int)(e - strips) | UE_STRIP_TEXTURED;
    return -1;
}

// The index's lines a draw matches: of the lines with its key (sorted together, from *first
// to *end), those with its check point.
static void key_lines(uint32_t strip, const struct strip **first, const struct strip **end)
{
    const struct strip *e, *a, *b;
    e = &strips[strip & ~UE_STRIP_TEXTURED], a = b = e;
    while (a > strips && a[-1].key == e->key && a[-1].ntris == e->ntris) a--;
    while (b < strips + nstrips && b->key == e->key && b->ntris == e->ntris) b++;
    *first = a, *end = b;
}

// Whether a line is one the draw (`strip`, as ue_scene_strip gave it) matches: at its check
// point, and of the texture drawn when that is known.
static int same_line(const struct strip *a, uint32_t strip)
{
    const struct strip *b = &strips[strip & ~UE_STRIP_TEXTURED];
    return fabsf(a->check[0] - b->check[0]) <= 0.02f && fabsf(a->check[1] - b->check[1]) <= 0.02f &&
           fabsf(a->check[2] - b->check[2]) <= 0.02f && (!(strip & UE_STRIP_TEXTURED) || a->mat == b->mat);
}

static uint32_t mat_hash(const float *m)
{
    uint32_t h = 2166136261u;
    const uint8_t *p = (const uint8_t *)m;
    for (int i = 0; i < 48; i++) h = (h ^ p[i]) * 16777619u;
    return h;
}

// The run a matrix noted this frame belongs to, or -1; with run >= 0, notes it as that run's.
static int mat_run(uint32_t mat, int run)
{
    for (uint32_t h = mat_hash(frame_mats[mat]), k = 0; k < 64; k++, h++) {
        __typeof__(mat_table[0]) *e = &mat_table[h % MAT_TABLE];
        if (e->gen != mat_gen) {
            if (run >= 0) e->gen = mat_gen, e->mat = mat, e->run = (uint32_t)run;
            return -1;
        }
        if (!memcmp(frame_mats[e->mat], frame_mats[mat], 48)) return (int)e->run;
    }
    return -1;
}

// The models of a run that a strip is also part of (into out), how many.
static uint32_t common(const struct run *r, const uint32_t *models, uint32_t n, uint32_t *out)
{
    uint32_t k = 0;
    for (uint32_t i = 0; i < r->nmodels; i++)
        for (uint32_t j = 0; j < n; j++)
            if (r->models[i] == models[j]) {
                out[k++] = models[j];
                break;
            }
    return k;
}

static int run_has(const struct run *r, uint32_t entry)
{
    for (uint32_t i = r->first; i != UINT32_MAX; i = notes[i].next)
        if (notes[i].entry == entry) return 1;
    return 0;
}

int ue_scene_note(int strip, const uint32_t (*vs_f)[4])
{
    if (strip < 0 || (size_t)(strip & ~UE_STRIP_TEXTURED) >= nstrips || nnotes == MAX_NOTES || nruns == MAX_RUNS) return -1;
    // Its lines: the models it is part of, the slots they load. Only the slots every line
    // loads are surely this draw's (the rest may hold the last draw's bones): those tell its run.
    uint32_t models[MAX_CANDIDATES], nm = 0, nslot = 0;
    uint64_t mask = ~0ull;
    const struct strip *lo, *hi;
    key_lines((uint32_t)strip, &lo, &hi);
    for (const struct strip *e = lo; e < hi; e++) {
        if (!same_line(e, (uint32_t)strip)) continue;
        uint32_t j = 0;
        while (j < nm && models[j] != e->model) j++;
        if (j == nm && nm < MAX_CANDIDATES) models[nm++] = e->model;
        uint64_t own = 0;
        for (uint32_t k = 0; k < e->nslots; k++) {
            uint32_t sl = slot_bone[e->first + k][0];
            if (48 + 3 * sl + 2 >= 256 || sl >= 64) return -1;
            own |= 1ull << sl;
            if (sl + 1 > nslot) nslot = sl + 1;
        }
        mask &= own;
    }
    if (!nm || !mask || nmats + nslot > MAX_MATS) return -1;
    uint32_t mat = nmats;
    for (uint32_t sl = 0; sl < nslot; sl++) memcpy(frame_mats[mat + sl], vs_f[48 + 3 * sl], 48);
    // The run of a matrix it shares (the same bone of the same model), else the last run
    // begun if this strip is new to it and near it, else a run of its own.
    uint32_t both[MAX_CANDIDATES], nboth = 0;
    int into = -1;
    for (uint32_t sl = 0; sl < nslot && into < 0; sl++) {
        if (!(mask >> sl & 1)) continue;
        int r = mat_run(mat + sl, -1);
        if (r < 0) continue;
        if (run_has(&runs[r], (uint32_t)strip)) return -1;  // the same strip drawn again (another pass)
        if ((nboth = common(&runs[r], models, nm, both))) into = r;
    }
    if (into < 0 && nruns) {
        struct run *r = &runs[nruns - 1];
        const float *m = frame_mats[mat + (uint32_t)__builtin_ctzll(mask)];
        float dx = m[3] - r->at[0], dy = m[7] - r->at[1], dz = m[11] - r->at[2];
        if (!run_has(r, (uint32_t)strip) && dx * dx + dy * dy + dz * dz < 128.0f * 128.0f &&
            (nboth = common(r, models, nm, both)))
            into = (int)nruns - 1;
    }
    nmats += nslot;
    struct note *nt = &notes[nnotes];
    *nt = (struct note){.entry = (uint32_t)strip, .mat = mat, .next = UINT32_MAX, .slots = mask};
    if (into < 0) {
        into = (int)nruns++;
        struct run *r = &runs[into];
        r->nmodels = nm, memcpy(r->models, models, sizeof *models * nm);
        r->first = r->last = nnotes;
        const float *m = frame_mats[mat + (uint32_t)__builtin_ctzll(mask)];
        r->at[0] = m[3], r->at[1] = m[7], r->at[2] = m[11];
    } else {
        struct run *r = &runs[into];
        r->nmodels = nboth, memcpy(r->models, both, sizeof *both * nboth);
        notes[r->last].next = nnotes, r->last = nnotes;
    }
    nnotes++;
    for (uint32_t sl = 0; sl < nslot; sl++)
        if (mask >> sl & 1) mat_run(mat + sl, into);
    return into;
}

// The materials seen drawn as faces (their names' hashes, open addressing, 0 empty).
#define STREAMED 4096
static uint32_t streamed[STREAMED];

static int streamed_has(uint32_t mat, int add)
{
    mat |= !mat;
    for (uint32_t k = 0, h = mat; k < STREAMED; k++, h++) {
        uint32_t *e = &streamed[h % STREAMED];
        if (*e == mat) return 1;
        if (!*e) {
            if (add) *e = mat;
            return 0;
        }
    }
    return 0;
}

int ue_scene_streamed(int strip)
{
    return strip >= 0 && (size_t)(strip & ~UE_STRIP_TEXTURED) < nstrips && streamed_has(strips[strip & ~UE_STRIP_TEXTURED].mat, 0);
}

// This frame's faces: each a strip's vertices (8 floats each, as struct ue_scene_face has
// them) and triangles, and its run (-1 until the frame is handed over, for a face drawn
// from dynamic buffers).
#define MAX_FACES 1024
#define FACE_FLOATS (1u << 20)
#define FACE_INDICES (1u << 20)
struct face {
    uint32_t strip;
    int32_t run;
    uint32_t vert, nverts, idx, ntris;
    float centre[3];
};
static struct face faces[MAX_FACES];
static uint32_t nfaces, nface_floats, nface_idx;
static float face_verts[FACE_FLOATS];
static uint16_t face_idx[FACE_INDICES];

static const struct prop_elem *element(const struct prop_in *in, int usage, int type)
{
    for (int i = 0; i < in->nel; i++)
        if (in->el[i].usage == usage && in->el[i].index == 0 && (type < 0 || in->el[i].type == type) && in->data[in->el[i].stream])
            return &in->el[i];
    return NULL;
}

static const uint8_t *at(const struct prop_in *in, const struct prop_elem *e, uint32_t v)
{
    return in->data[e->stream] + (size_t)v * in->stride[e->stream] + e->offset;
}

void ue_scene_face(int strip, int run, const struct prop_in *in, const uint32_t (*vs_f)[4])
{
    if (strip < 0 || (size_t)(strip & ~UE_STRIP_TEXTURED) >= nstrips || nfaces == MAX_FACES) return;
    const struct prop_elem *pe = element(in, 0, 2), *ne = element(in, 3, 2), *te = element(in, 5, 1);
    const struct prop_elem *we = element(in, 1, -1), *ie = element(in, 2, -1);
    if (!pe || !te || (we && we->type > 3) || (ie && ie->type != 4 && ie->type != 5)) return;
    uint32_t low = UINT32_MAX, high = 0;
    for (uint32_t i = 0; i < in->ntris * 3; i++) {
        uint32_t v = in->idx[i];
        if (v >= in->nverts[pe->stream] || v >= in->nverts[te->stream] || (ne && v >= in->nverts[ne->stream]) ||
            (we && v >= in->nverts[we->stream]) || (ie && v >= in->nverts[ie->stream]))
            return;
        low = v < low ? v : low, high = v > high ? v : high;
    }
    uint32_t nv = high - low + 1;
    if (nv > 65535 || nface_floats + 8 * nv > FACE_FLOATS || nface_idx + 3 * in->ntris > FACE_INDICES) return;
    // Each vertex as the vertex shader puts it in the world: by the matrices in the slots its
    // blend indices name (c48 + 3 * slot), weighted (the last weight what the others leave),
    // or without them by the one in c48.
    float *out = face_verts + nface_floats, centre[3] = {0, 0, 0};
    int nw = we ? we->type + 1 : 0, nb = ie ? (nw + 1 < 4 ? nw + 1 : 4) : 1;
    const struct strip *line = &strips[strip & ~UE_STRIP_TEXTURED];
    uint64_t loads = 0;  // the slots the strip loads: any other holds another draw's matrix
    for (uint32_t k = 0; k < line->nslots; k++)
        if (slot_bone[line->first + k][0] < 64) loads |= 1ull << slot_bone[line->first + k][0];
    if (!ie) loads = 1;
    // Vertices in the range that no triangle uses (another strip's) are put at the middle (below).
    static uint8_t used[65536];
    memset(used, 0, nv);
    for (uint32_t i = 0; i < in->ntris * 3; i++) used[in->idx[i] - low] = 1;
    for (uint32_t v = low; v <= high; v++, out += 8) {
        if (!used[v - low]) {
            memset(out, 0, 32);
            continue;
        }
        const float *p = (const float *)at(in, pe, v), *n = ne ? (const float *)at(in, ne, v) : NULL;
        const float *uv = (const float *)at(in, te, v);
        float w[4] = {1, 0, 0, 0}, left = 1;
        uint8_t sl[4] = {0, 0, 0, 0};
        if (ie) {
            memcpy(sl, at(in, ie, v), 4);
            const float *wv = we ? (const float *)at(in, we, v) : NULL;
            for (int k = 0; k < nb; k++) {
                w[k] = k < nw ? wv[k] : left;
                left -= w[k];
            }
        }
        float q[3] = {0, 0, 0}, m3[3] = {0, 0, 0}, sum = 0;
        for (int k = 0; k < nb; k++) {
            if (!(w[k] > 0) || sl[k] >= 64 || !(loads >> sl[k] & 1)) w[k] = 0;
            sum += w[k];
        }
        if (!(sum > 0)) return;
        for (int k = 0; k < nb; k++) {
            if (w[k] == 0) continue;
            w[k] /= sum;
            const float *m = (const float *)vs_f[48 + 3 * sl[k]];
            for (int r = 0; r < 3; r++) {
                q[r] += w[k] * (m[4 * r] * p[0] + m[4 * r + 1] * p[1] + m[4 * r + 2] * p[2] + m[4 * r + 3]);
                if (n) m3[r] += w[k] * (m[4 * r] * n[0] + m[4 * r + 1] * n[1] + m[4 * r + 2] * n[2]);
            }
        }
        float len = sqrtf(m3[0] * m3[0] + m3[1] * m3[1] + m3[2] * m3[2]);
        if (!isfinite(q[0]) || !isfinite(q[1]) || !isfinite(q[2]) || !isfinite(len) || !isfinite(uv[0]) || !isfinite(uv[1])) return;
        for (int r = 0; r < 3; r++) out[r] = q[r], out[3 + r] = len > 0 ? m3[r] / len : 0, centre[r] += q[r];
        out[6] = uv[0], out[7] = uv[1];
    }
    uint32_t nused = 0;
    for (uint32_t i = 0; i < nv; i++) nused += used[i];
    for (int r = 0; r < 3; r++) centre[r] /= nused;
    for (uint32_t i = 0; i < nv; i++)  // the unused ones at the middle, out of the way of the bounds
        if (!used[i]) memcpy(face_verts + nface_floats + 8 * i, centre, 12), face_verts[nface_floats + 8 * i + 5] = 1;
    // A face drawn again (another pass of the same draw) is left out.
    for (uint32_t i = 0; i < nfaces; i++)
        if (faces[i].strip == (uint32_t)strip && fabsf(faces[i].centre[0] - centre[0]) < 0.05f &&
            fabsf(faces[i].centre[1] - centre[1]) < 0.05f && fabsf(faces[i].centre[2] - centre[2]) < 0.05f)
            return;
    struct face *f = &faces[nfaces++];
    *f = (struct face){(uint32_t)strip, run, nface_floats, nv, nface_idx, in->ntris, {centre[0], centre[1], centre[2]}};
    for (uint32_t i = 0; i < in->ntris * 3; i++) face_idx[nface_idx + i] = (uint16_t)(in->idx[i] - low);
    nface_floats += 8 * nv, nface_idx += 3 * in->ntris;
    if (run < 0 && !streamed_has(line->mat, 1))  // newly seen as a face
        fprintf(stderr, "[ue] scene: %s (%s) is drawn as a face: %u triangles, %u vertices, %s, at %.1f %.1f %.1f\n",
                line->name, names[line->model], in->ntris, nv,
                ie ? (we ? "skinned by its blend indices and weights" : "skinned by its blend indices") : "placed by c48",
                centre[0], centre[1], centre[2]);
}

// A face's run, for one drawn from dynamic buffers: of the runs handed over (rec >= 0) whose
// model has the face's strip (a line with its triangles and material: flexes move the check
// point, and shared parts such as teeth list the same strip for many models), the one with a strip drawn nearest the face (where each
// strip's check point is put by its matrices).
static int face_run(const struct face *f, const int32_t *rec, const uint32_t *rec_model)
{
    const struct strip *lo, *hi;
    key_lines(f->strip, &lo, &hi);
    int best = -1;
    float bd = 48.0f * 48.0f;
    for (uint32_t r = 0; r < nruns; r++) {
        if (rec[r] < 0) continue;
        int has = 0;
        for (const struct strip *e = lo; e < hi && !has; e++)
            has = e->model == rec_model[r] && e->mat == strips[f->strip & ~UE_STRIP_TEXTURED].mat;
        if (!has) continue;
        for (uint32_t i = runs[r].first; i != UINT32_MAX; i = notes[i].next) {
            const struct strip *line = &strips[notes[i].entry & ~UE_STRIP_TEXTURED];
            for (uint32_t sl = 0; sl < 64; sl++) {
                if (!(notes[i].slots >> sl & 1)) continue;
                const float *m = frame_mats[notes[i].mat + sl], *c = line->check;
                float d2 = 0;
                for (int k = 0; k < 3; k++) {
                    float d = m[4 * k] * c[0] + m[4 * k + 1] * c[1] + m[4 * k + 2] * c[2] + m[4 * k + 3] - f->centre[k];
                    d2 += d * d;
                }
                if (d2 < bd) bd = d2, best = (int)r;
            }
        }
    }
    return best;
}

// A run as its model: of the models that have all its strips, the one with the fewest
// strips at that level of detail (the one drawn whole); every bone its strips load.
static int run_model(const struct run *r, struct model *md)
{
    uint32_t best = UINT32_MAX, fewest = UINT32_MAX;
    const struct strip *lo, *hi;
    key_lines(notes[r->first].entry, &lo, &hi);
    for (uint32_t i = 0; i < r->nmodels; i++) {
        uint32_t lod = 0;
        for (const struct strip *e = lo; e < hi; e++)
            if (e->model == r->models[i] && same_line(e, notes[r->first].entry)) {
                lod = e->lod < LODS ? e->lod : LODS - 1;
                break;
            }
        if (per_lod[r->models[i]][lod] < fewest) fewest = per_lod[r->models[i]][lod], best = r->models[i];
    }
    if (best == UINT32_MAX) return 0;
    md->id = best, md->bones = 0;
    memset(md->set, 0, sizeof md->set);
    for (uint32_t i = r->first; i != UINT32_MAX; i = notes[i].next) {
        const struct strip *line = NULL;
        key_lines(notes[i].entry, &lo, &hi);
        for (const struct strip *x = lo; x < hi && !line; x++)
            if (x->model == best && same_line(x, notes[i].entry)) line = x;
        if (!line) continue;
        for (uint32_t k = 0; k < line->nslots; k++) {
            uint32_t sl = slot_bone[line->first + k][0], b = slot_bone[line->first + k][1];
            if (b >= MAX_BONES || sl >= 64) continue;
            memcpy(md->m[b], frame_mats[notes[i].mat + sl], 48);
            md->set[b / 32] |= 1u << (b % 32);
            if (b + 1 > md->bones) md->bones = b + 1;
        }
    }
    return md->bones > 0;
}

// One of the map's static props: a model drawn where the map places one (every bone of a
// prop at rest is at its origin).
static int is_static(const struct model *md)
{
    int b = -1;
    for (uint32_t i = 0; i < md->bones && b < 0; i++)
        if (md->set[i / 32] >> (i % 32) & 1) b = (int)i;
    if (b < 0) return 1;
    const float *m = md->m[b];
    for (size_t i = 0; i < nstatics; i++)
        if (statics[i].model == md->id && fabsf(m[3] - statics[i].origin[0]) < 1.0f &&
            fabsf(m[7] - statics[i].origin[1]) < 1.0f && fabsf(m[11] - statics[i].origin[2]) < 1.0f)
            return 1;
    return 0;
}

static int by_corner(const void *a, const void *b)
{
    const struct corner *x = a, *y = b;
    for (int k = 0; k < 3; k++)
        if (x->q[k] != y->q[k]) return x->q[k] < y->q[k] ? -1 : 1;
    return x->model < y->model ? -1 : x->model > y->model;
}

static void quantise(const float *p, int32_t q[3])
{
    for (int k = 0; k < 3; k++) q[k] = (int32_t)lroundf(p[k] * 8);
}

static int play_mode(void);

void ue_scene_note_world(const struct bl_bsp_world *w)
{
    if (!play_mode()) return;
    free(corners), free(rest);
    corners = NULL, rest = NULL, ncorners = 0, nrest = w->nmodels;
    rest = calloc(w->nmodels ? w->nmodels : 1, sizeof *rest);
    size_t cap = 0;
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        if (f->model <= 0 || f->model >= w->nmodels) continue;
        memcpy(rest[f->model], f->origin, sizeof *rest);
        for (int k = 0; k < f->count; k++) {
            if (ncorners == cap) corners = realloc(corners, sizeof *corners * (cap = cap ? cap * 2 : 4096));
            quantise(w->verts[w->index[f->first + k]], corners[ncorners].q);
            corners[ncorners++].model = (uint32_t)f->model;
        }
    }
    qsort(corners, ncorners, sizeof *corners, by_corner);
    size_t n = 0;  // each corner once per model
    for (size_t i = 0; i < ncorners; i++)
        if (!n || by_corner(&corners[n - 1], &corners[i])) corners[n++] = corners[i];
    ncorners = n;
    fprintf(stderr, "[ue] scene: %zu corners of brush entities\n", ncorners);
}

// The models whose corners include p (a run of corners).
static const struct corner *corners_at(const float *p, size_t *n)
{
    struct corner k = {.model = 0};
    quantise(p, k.q);
    *n = 0;
    size_t lo = 0, hi = ncorners;
    while (lo < hi) {  // the first not below (q, 0)
        size_t mid = (lo + hi) / 2;
        if (by_corner(&corners[mid], &k) < 0) lo = mid + 1;
        else hi = mid;
    }
    while (lo + *n < ncorners && !memcmp(corners[lo + *n].q, k.q, sizeof k.q)) (*n)++;
    return corners + lo;
}

int ue_scene_brush(const struct prop_in *in, const uint32_t (*vs_f)[4])
{
    if (!ncorners || in->ntris < 1) return -1;
    const struct prop_elem *pe = NULL;
    for (int i = 0; i < in->nel; i++)
        if (in->el[i].usage == 0 && in->el[i].index == 0 && in->el[i].type == 2) pe = &in->el[i];
    if (!pe || !in->data[pe->stream]) return -1;
    const float *p[3];
    for (int k = 0; k < 3; k++) {
        if (in->idx[k] >= in->nverts[pe->stream]) return -1;
        p[k] = (const float *)(in->data[pe->stream] + (size_t)in->idx[k] * in->stride[pe->stream] + pe->offset);
    }
    // The models with all three corners; of those the one standing nearest where the matrix puts it.
    size_t n0, n1, n2;
    const struct corner *a = corners_at(p[0], &n0), *b = corners_at(p[1], &n1), *c = corners_at(p[2], &n2);
    const float *m = (const float *)vs_f[48];
    int best = -1;
    float bd = 0;
    for (size_t i = 0; i < n0; i++) {
        uint32_t md = a[i].model;
        int in1 = 0, in2 = 0;
        for (size_t j = 0; j < n1; j++) in1 |= b[j].model == md;
        for (size_t j = 0; j < n2; j++) in2 |= c[j].model == md;
        if (!in1 || !in2 || (int)md >= nrest) continue;
        float dx = m[3] - rest[md][0], dy = m[7] - rest[md][1], dz = m[11] - rest[md][2];
        float d = dx * dx + dy * dy + dz * dz;
        if (best < 0 || d < bd) best = (int)md, bd = d;
    }
    return best;
}

void ue_scene_note_brush(int model, const uint32_t (*vs_f)[4])
{
    for (uint32_t i = 0; i < nbrushes; i++)
        if (frame_brushes[i].model == (uint32_t)model) return;
    if (nbrushes == UE_SCENE_BRUSHES) return;
    frame_brushes[nbrushes].model = (uint32_t)model;
    for (int r = 0; r < 3; r++) memcpy(frame_brushes[nbrushes].m + 4 * r, vs_f[48 + r], 16);
    const float *m = frame_brushes[nbrushes].m;
    static int logged;
    if (logged++ < 4)
        fprintf(stderr, "[ue] scene: brush entity %d drawn at %.1f %.1f %.1f (stands at %.1f %.1f %.1f)\n", model, m[3], m[7],
                m[11], rest[model][0], rest[model][1], rest[model][2]);
    nbrushes++;
}

void ue_scene_publish(uint32_t frame)
{
    static struct ue_scene *shm;
    static int failed;
    if (!loaded) load();
    if (!shm && !failed) {
        shm_unlink("/bl_ue_scene");
        int fd = shm_open("/bl_ue_scene", O_CREAT | O_RDWR, 0600);
        if (fd < 0 || ftruncate(fd, sizeof *shm + UE_SCENE_BYTES) != 0) {
            fprintf(stderr, "[ue] scene: no shared memory (%s)\n", strerror(errno));
            if (fd >= 0) close(fd);
            failed = 1;
            return;
        }
        void *p = mmap(NULL, sizeof *shm + UE_SCENE_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        close(fd);
        if (p == MAP_FAILED) {
            failed = 1;
            return;
        }
        shm = p;
        memcpy(shm->magic, "BLSC", 4);
        fprintf(stderr, "[ue] scene: shared memory /bl_ue_scene\n");
    }
    if (!shm) return;
    struct bl_dlight dl[UE_SCENE_LIGHTS];
    int ndl = bl_dynamic_lights(dl, UE_SCENE_LIGHTS);
    __atomic_fetch_add(&shm->seq, 1, __ATOMIC_ACQ_REL);  // odd: being written
    for (int i = 0; i < UE_SCENE_STYLES; i++) shm->style[i] = bl_light_style(i) / (float)BL_LIGHT_STYLE_NORMAL;
    shm->lights = 0;
    for (int i = 0; i < ndl; i++) {
        struct ue_scene_light *l = &shm->light[shm->lights++];
        memcpy(l->origin, dl[i].origin, sizeof l->origin);
        memcpy(l->color, dl[i].color, sizeof l->color);
        l->radius = dl[i].radius;
        l->flags = dl[i].flags | (dl[i].entity ? 4 : 0);
    }
    memcpy(shm->brush, frame_brushes, sizeof *frame_brushes * nbrushes);
    shm->brushes = nbrushes;
    nbrushes = 0;
    uint8_t *out = (uint8_t *)(shm + 1);
    size_t at = 0;
    uint32_t count = 0, fresh = 0;
    static struct model built;
    static int32_t rec[MAX_RUNS];  // each run's model as handed over, or -1
    static uint32_t rec_model[MAX_RUNS];
    struct model *md = &built;
    for (uint32_t i = 0; i < nruns; i++) rec[i] = -1;
    for (uint32_t i = 0; i < nruns; i++) {
        if (!run_model(&runs[i], md) || is_static(md)) continue;
        size_t need = sizeof(struct ue_scene_model) + (size_t)md->bones * 48;
        if (at + need > UE_SCENE_BYTES) break;
        rec[i] = (int32_t)count, rec_model[i] = md->id;
        // Bones not given this frame take the lowest one given.
        int low = -1;
        for (uint32_t b = 0; b < md->bones && low < 0; b++)
            if (md->set[b / 32] >> (b % 32) & 1) low = (int)b;
        struct ue_scene_model h = {.id = md->id, .bones = md->bones};
        memcpy(h.set, md->set, sizeof h.set);
        memcpy(out + at, &h, sizeof h);
        float *mo = (float *)(out + at + sizeof h);
        for (uint32_t b = 0; b < md->bones; b++)
            memcpy(mo + 12 * b, md->m[(md->set[b / 32] >> (b % 32) & 1) ? b : (uint32_t)low], 48);
        at += need, count++;
        if (seen && !seen[md->id]) seen[md->id] = 1, fresh++;
    }
    // The faces, each of its run's model.
    uint32_t nf = 0;
    static int lost_logged;
    for (uint32_t i = 0; i < nfaces; i++) {
        const struct face *f = &faces[i];
        int r = f->run >= 0 ? f->run : face_run(f, rec, rec_model);
        if (r < 0 || (uint32_t)r >= nruns || rec[r] < 0) {
            if (f->run < 0 && lost_logged++ < 4)
                fprintf(stderr, "[ue] scene: a face (%s) drawn at %.1f %.1f %.1f is of no model drawn near it\n",
                        strips[f->strip & ~UE_STRIP_TEXTURED].name, f->centre[0], f->centre[1], f->centre[2]);
            continue;
        }
        size_t tri_bytes = ((size_t)f->ntris * 6 + 3) & ~(size_t)3;
        size_t need = sizeof(struct ue_scene_face) + (size_t)f->nverts * 32 + tri_bytes;
        if (at + need > UE_SCENE_BYTES) break;
        struct ue_scene_face h = {.model = (uint32_t)rec[r], .nverts = f->nverts, .ntris = f->ntris};
        snprintf(h.material, sizeof h.material, "%s", strips[f->strip & ~UE_STRIP_TEXTURED].name);
        memcpy(out + at, &h, sizeof h);
        memcpy(out + at + sizeof h, face_verts + f->vert, (size_t)f->nverts * 32);
        memset(out + at + sizeof h + (size_t)f->nverts * 32, 0, tri_bytes);
        memcpy(out + at + sizeof h + (size_t)f->nverts * 32, face_idx + f->idx, (size_t)f->ntris * 6);
        at += need, nf++;
    }
    shm->models = count, shm->faces = nf, shm->bytes = (uint32_t)at, shm->frame = frame;
    __atomic_fetch_add(&shm->seq, 1, __ATOMIC_ACQ_REL);  // even: written
    nnotes = nruns = nmats = 0, mat_gen++;  // the next frame starts over
    nfaces = nface_floats = nface_idx = 0;
    // The models seen on this map, for tools/ue_models.py to make for Unreal.
    if (fresh && map_name[0] && dir[0]) {
        char path[1200];
        snprintf(path, sizeof path, "%s/ue_play/models_seen_%s.txt", dir, map_name);
        FILE *f = fopen(path, "w");
        if (f) {
            for (size_t i = 0; i < nnames; i++)
                if (seen[i]) fprintf(f, "%s\n", names[i]);
            fclose(f);
        }
    }
}

// Only in play mode: without BL_UE_PLAY the game does none of this work.
static int play_mode(void)
{
    static int on = -1;
    if (on < 0) on = getenv("BL_UE_PLAY") && strcmp(getenv("BL_UE_PLAY"), "0");
    return on;
}

void ue_scene_note_map(const char *host_path)
{
    if (!play_mode()) return;
    if (!loaded) load();
    const char *b = strrchr(host_path, '/');
    b = b ? b + 1 : host_path;
    size_t n = strlen(b);
    if (n < 5 || n - 4 >= sizeof map_name) return;
    if (!strncasecmp(map_name, b, n - 4) && !map_name[n - 4]) return;
    for (size_t i = 0; i < n - 4; i++) map_name[i] = (char)(b[i] >= 'A' && b[i] <= 'Z' ? b[i] + 32 : b[i]);
    map_name[n - 4] = 0;
    if (seen) memset(seen, 0, nnames);  // no lists (load): nothing recognised
    free(statics);
    statics = NULL, nstatics = 0;
    // The static props lump (game lump "prps", version 4: as tools/ue_export_props.py reads it).
    FILE *f = fopen(host_path, "rb");
    if (!f) return;
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *d = size > 1032 ? malloc((size_t)size) : NULL;
    if (!d || fread(d, 1, (size_t)size, f) != (size_t)size) {
        fclose(f), free(d);
        return;
    }
    fclose(f);
#define I32(o) ((o) + 4 <= size ? *(const int32_t *)(d + (o)) : 0)
    long go = I32(8 + 16 * 35), count = I32(go);
    for (long i = 0; i < count && i < 64; i++) {
        long e = go + 4 + 16 * i;
        if (e + 16 > size || (memcmp(d + e, "sprp", 4) && memcmp(d + e, "prps", 4))) continue;
        if (*(const uint16_t *)(d + e + 6) != 4) break;
        long fo = I32(e + 8), nn = I32(fo);
        if (nn < 0 || fo + 4 + 128 * nn > size) break;
        long p = fo + 4 + 128 * nn, nl = I32(p);
        p += 4 + 2 * nl;
        long np = I32(p);
        p += 4;
        if (np < 0 || p + 56 * np > size) break;
        uint32_t *ids = malloc(sizeof *ids * (nn ? nn : 1));
        for (long k = 0; k < nn; k++) {
            char nm[129];
            memcpy(nm, d + fo + 4 + 128 * k, 128), nm[128] = 0;
            for (char *c = nm; *c; c++) *c = *c == '\\' ? '/' : (*c >= 'A' && *c <= 'Z') ? *c + 32 : *c;
            ids[k] = UINT32_MAX;
            for (size_t j = 0; j < nnames; j++)
                if (!strcmp(names[j], nm)) ids[k] = (uint32_t)j;
        }
        statics = malloc(sizeof *statics * (np ? np : 1));
        for (long k = 0; k < np; k++) {
            const uint8_t *q = d + p + 56 * k;
            uint16_t m = *(const uint16_t *)(q + 24);
            if (m >= nn || ids[m] == UINT32_MAX) continue;
            statics[nstatics].model = ids[m];
            memcpy(statics[nstatics].origin, q, 12);
            nstatics++;
        }
        free(ids);
        break;
    }
#undef I32
    free(d);
    fprintf(stderr, "[ue] scene: %s, %zu static props left to Unreal\n", map_name, nstatics);
}
