// The map's lights and visibility, from its .bsp (Source's VBSP version 17 as Bloodlines
// has it): the world lights lump (the lights the map compiler baked, with their falloff
// and spot cones), the BSP tree (planes, nodes, leaves) to find the camera's leaf and to
// test lines against solid space, and the visibility lump (which clusters of leaves can
// see which). Read when the game opens the file (bl_k32_CreateFileA_c).

#include "bl_bsp.h"
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

struct plane { float n[3], d; };
struct node { int plane, child[2]; };
struct leaf { int contents, cluster; };

static struct map {
    char path[1024];
    struct plane *planes;
    struct node *nodes;
    struct leaf *leaves;
    int nplanes, nnodes, nleaves;
    uint8_t *vis;  // the visibility lump; NULL: everything sees everything
    int vis_len, nclusters;
    struct bl_light *lights;
    int *light_cluster;
    int *light_src;  // each light's place in the lump (bl_bsp_world's lights)
    int nlights;
} *map;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
// The open map's surfaces go to the lighting rebake (d3d9/lm_bake.m), which keeps them.
void bl_map_note(struct bl_bsp_world *w, const char *host_path);

static int rd32(const uint8_t *p) { int v; memcpy(&v, p, 4); return v; }
static float rdf(const uint8_t *p) { float v; memcpy(&v, p, 4); return v; }
static int rd16(const uint8_t *p) { int16_t v; memcpy(&v, p, 2); return v; }

static void free_map(struct map *m)
{
    if (!m) return;
    free(m->planes), free(m->nodes), free(m->leaves), free(m->vis), free(m->lights), free(m->light_cluster), free(m->light_src);
    free(m);
}

// A key's value in one entity's text ("key" "value" pairs), or 0.
static int ent_value(const char *e, const char *key, char *out, size_t outlen)
{
    size_t kl = strlen(key);
    for (const char *q = strchr(e, '"'); q; q = strchr(q + 1, '"')) {
        if (strncasecmp(q + 1, key, kl) || q[1 + kl] != '"') continue;
        const char *v = strchr(q + 2 + kl, '"'), *w = v ? strchr(v + 1, '"') : NULL;
        if (!w || (size_t)(w - v - 1) >= outlen) return 0;
        memcpy(out, v + 1, (size_t)(w - v - 1)), out[w - v - 1] = 0;
        return 1;
    }
    return 0;
}

// The map's lamps carry a glow sprite (env_sprite, a glow material) at the bulb, but the
// mapper put the light itself a little off it: the pier lamps' 10 units out along the
// arm, others' 20. A light whose nearest glow sprite is within 24 units moves onto it,
// so the haze and glints start at the bulb.
// The glow sprite (of ng at g) a light at o belongs to, to give its light from (-1 none, or
// already there): the nearest within 24 units; else, for a spot shining down, one 24 to 100
// units under it and within 16 to the side (sm_hub_1's lamp post at -1313 1667, whose light
// hangs over its arm, 65 units above the globe).
static int glow_of(const float (*g)[3], int ng, const float o[3], int spot, const float dir[3])
{
    float best = 24.0f * 24.0f;
    int at = -1;
    for (int j = 0; j < ng; j++) {
        float dx = g[j][0] - o[0], dy = g[j][1] - o[1], dz = g[j][2] - o[2], d2 = dx * dx + dy * dy + dz * dz;
        if (d2 < best) best = d2, at = j;
    }
    if (at >= 0) return best > 1.0f ? at : -1;
    if (!spot || dir[2] > -0.7f) return -1;
    for (int j = 0; j < ng; j++) {
        float dx = g[j][0] - o[0], dy = g[j][1] - o[1], up = o[2] - g[j][2];
        if (dx * dx + dy * dy <= 16.0f * 16.0f && up > 24.0f && up <= 100.0f) return j;
    }
    return -1;
}

static void snap_to_glows(struct map *m, const uint8_t *ents, int len)
{
    char *t = malloc((size_t)len + 1);
    if (!t) return;
    memcpy(t, ents, (size_t)len), t[len] = 0;
    float (*g)[3] = NULL;
    int ng = 0, cap = 0;
    for (char *b = strchr(t, '{'); b; b = strchr(b + 1, '{')) {
        char *end = strchr(b, '}');
        if (!end) break;
        *end = 0;
        char cls[64], model[256], org[96];
        float o[3];
        if (ent_value(b, "classname", cls, sizeof cls) && !strcasecmp(cls, "env_sprite") &&
            ent_value(b, "model", model, sizeof model) && strcasestr(model, "glow") &&
            ent_value(b, "origin", org, sizeof org) && sscanf(org, "%f %f %f", &o[0], &o[1], &o[2]) == 3) {
            if (ng == cap) {
                cap = cap ? 2 * cap : 64;
                float (*n)[3] = realloc(g, (size_t)cap * sizeof *g);
                if (!n) break;
                g = n;
            }
            memcpy(g[ng++], o, sizeof o);
        }
        *end = '}';
        b = end;
    }
    int moved = 0;
    for (int i = 0; i < m->nlights; i++) {
        struct bl_light *l = &m->lights[i];
        int at = glow_of(g, ng, l->pos, l->spot, l->dir);
        if (at >= 0) memcpy(l->pos, g[at], sizeof g[at]), moved++;
    }
    if (moved) fprintf(stderr, "[bsp] %d lights moved onto their lamp's glow\n", moved);
    free(g), free(t);
}

// The whole of a map's file, or NULL.
static uint8_t *read_file(const char *path, long *size)
{
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = *size = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *d = n > 0 ? malloc((size_t)n) : NULL;
    if (d && fread(d, 1, (size_t)n, f) != (size_t)n) free(d), d = NULL;
    fclose(f);
    return d;
}

static pthread_mutex_t file_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { char path[1024]; uint8_t *data; long size; int holders; } files[2];  // two maps at most at a time

const uint8_t *bl_map_file(const char *host_path, long *size)
{
    pthread_mutex_lock(&file_lock);
    int at = -1;
    for (int i = 0; i < 2 && (at < 0 || !files[at].data); i++)
        if (files[i].data ? !strcmp(files[i].path, host_path) : at < 0) at = i;
    uint8_t *d = at >= 0 ? files[at].data : NULL;
    if (d) {
        files[at].holders++, *size = files[at].size;
    } else if ((d = read_file(host_path, size)) && at >= 0 && strlen(host_path) < sizeof files[at].path) {
        strcpy(files[at].path, host_path);
        files[at].data = d, files[at].size = *size, files[at].holders = 1;
    }
    pthread_mutex_unlock(&file_lock);
    return d;
}

void bl_map_file_done(const uint8_t *data)
{
    pthread_mutex_lock(&file_lock);
    int at = -1;
    for (int i = 0; i < 2; i++)
        if (data && files[i].data == data) at = i;
    int last = at < 0 || !--files[at].holders;
    if (last && at >= 0) files[at].data = NULL;
    pthread_mutex_unlock(&file_lock);
    if (last) free((void *)data);
}

static struct map *load(const char *path, const uint8_t *d, long size)
{
    if (size <= 1036 || memcmp(d, "VBSP", 4)) return NULL;
    struct map *m = calloc(1, sizeof *m);
    snprintf(m->path, sizeof m->path, "%s", path);
    const uint8_t *lump[64];
    int len[64];
    for (int i = 0; i < 64; i++) {
        int ofs = rd32(d + 8 + 16 * i), n = rd32(d + 12 + 16 * i);
        if (ofs < 0 || n < 0 || (long)ofs + n > size) ofs = 0, n = 0;
        lump[i] = d + ofs, len[i] = n;
    }
    m->nplanes = len[1] / 20, m->nnodes = len[5] / 32, m->nleaves = len[10] / 32;
    m->planes = calloc((size_t)m->nplanes + 1, sizeof *m->planes);
    m->nodes = calloc((size_t)m->nnodes + 1, sizeof *m->nodes);
    m->leaves = calloc((size_t)m->nleaves + 1, sizeof *m->leaves);
    for (int i = 0; i < m->nplanes; i++)
        for (int k = 0; k < 4; k++) (&m->planes[i].n[0])[k] = rdf(lump[1] + 20 * i + 4 * k);
    for (int i = 0; i < m->nnodes; i++) {
        const uint8_t *p = lump[5] + 32 * i;
        m->nodes[i].plane = rd32(p), m->nodes[i].child[0] = rd32(p + 4), m->nodes[i].child[1] = rd32(p + 8);
        if (m->nodes[i].plane < 0 || m->nodes[i].plane >= m->nplanes) m->nodes[i].plane = 0;
    }
    for (int i = 0; i < m->nleaves; i++)
        m->leaves[i].contents = rd32(lump[10] + 32 * i), m->leaves[i].cluster = rd16(lump[10] + 32 * i + 4);
    if (len[4] >= 4) {
        m->nclusters = rd32(lump[4]);
        if (m->nclusters > 0 && 4 + 8L * m->nclusters <= len[4]) {
            m->vis = malloc((size_t)len[4]);
            memcpy(m->vis, lump[4], (size_t)len[4]);
            m->vis_len = len[4];
        }
    }
    // dworldlight_t, 88 bytes: origin, intensity, normal, cluster, type, style, stopdot,
    // stopdot2, exponent, radius, constant, linear and quadratic attenuation, flags,
    // texinfo, owner. Types 1 (point) and 2 (spot) as the lights; 0 (a glowing surface)
    // and 3 and 5 (the sky) not.
    int n = len[15] / 88;
    m->lights = calloc((size_t)n + 1, sizeof *m->lights);
    m->light_cluster = calloc((size_t)n + 1, sizeof *m->light_cluster);
    m->light_src = calloc((size_t)n + 1, sizeof *m->light_src);
    for (int i = 0; i < n; i++) {
        const uint8_t *p = lump[15] + 88 * i;
        int type = rd32(p + 40);
        if (type != 1 && type != 2) continue;
        struct bl_light *l = &m->lights[m->nlights];
        for (int k = 0; k < 3; k++) l->pos[k] = rdf(p + 4 * k), l->color[k] = rdf(p + 12 + 4 * k), l->dir[k] = rdf(p + 24 + 4 * k);
        l->spot = type == 2;
        l->inner = l->spot ? rdf(p + 48) : 0, l->outer = l->spot ? rdf(p + 52) : 0;
        l->exponent = rdf(p + 56), l->radius = rdf(p + 60);
        for (int k = 0; k < 3; k++) l->att[k] = rdf(p + 64 + 4 * k);
        if (l->att[0] <= 0 && l->att[1] <= 0 && l->att[2] <= 0) l->att[2] = 1;
        if (l->color[0] <= 0 && l->color[1] <= 0 && l->color[2] <= 0) continue;
        l->fixture = 1;
        m->light_src[m->nlights] = i;
        m->light_cluster[m->nlights++] = rd32(p + 36);
    }
    snap_to_glows(m, lump[0], len[0]);
    fprintf(stderr, "[bsp] %s: %d lights, %d clusters\n",
            strrchr(path, '/') ? strrchr(path, '/') + 1 : path, m->nlights, m->nclusters);
    return m;
}

// The quest compass (bl_compass.c) learns the map too, where it is linked in.
__attribute__((weak)) void bl_compass_note_map(const char *host_path);
// The object shadows (metal_render.m) take the map's surfaces as casters, where linked in.
__attribute__((weak)) void bl_shadow_note_map(const struct bl_bsp_world *w, const char *host_path);
// The Unreal version's play mode (d3d9/ue_scene.c) takes its static props, where linked in.
__attribute__((weak)) void ue_scene_note_map(const char *host_path);
__attribute__((weak)) void ue_scene_note_world(const struct bl_bsp_world *w);
// The traced room echo (d3d9/traced_audio.c) takes its surfaces, where linked in.
__attribute__((weak)) void bl_audio_note_map(const struct bl_bsp_world *w, const char *host_path);

static struct bl_bsp_world *world_load(const char *path, const uint8_t *d, long size, int props, char *err, int errlen);

void bl_bsp_note_open(const char *host_path)
{
    size_t n = strlen(host_path);
    if (n < 4 || strcasecmp(host_path + n - 4, ".bsp") || !strcasestr(host_path, "/maps/")) return;
    if (bl_compass_note_map) bl_compass_note_map(host_path);
    if (ue_scene_note_map) ue_scene_note_map(host_path);
    pthread_mutex_lock(&lock);
    int same = map && !strcmp(map->path, host_path);
    pthread_mutex_unlock(&lock);
    if (same) return;
    long size = 0;
    const uint8_t *file = bl_map_file(host_path, &size);
    struct map *m = file ? load(host_path, file, size) : NULL;
    if (!m) return bl_map_file_done(file);
    pthread_mutex_lock(&lock);
    struct map *old = map;
    map = m;
    pthread_mutex_unlock(&lock);
    free_map(old);
    // Its surfaces too, for the lighting rebake (checked).
    char err[256], summary[1024];
    struct bl_bsp_world *w = world_load(host_path, file, size, 1, err, sizeof err);
    int bad = 0;
    if (!w) {
        fprintf(stderr, "[bsp] surfaces not read: %s\n", err);
    } else {
        bad = bl_bsp_world_check(w, summary, sizeof summary);
        fprintf(stderr, "[bsp] %s%s\n", summary, bad ? " -- LAYOUT NOT AS EXPECTED" : "");
    }
    if (!w || bad) {
        // No surfaces for this map. The renderer and the room echo still learn that the
        // map changed, with an empty world and no path for the rebake, so nothing of the
        // map before (its shadow casters, rain, window light, bake, probes, echo) stays.
        bl_bsp_world_free(w);
        struct bl_bsp_world *none = calloc(1, sizeof *none);
        if (!none) return bl_map_file_done(file);
        if (bl_shadow_note_map) bl_shadow_note_map(none, host_path);
        if (bl_audio_note_map) bl_audio_note_map(none, host_path);
        bl_map_note(none, "");
        bl_map_file_done(file);
        return;
    }
    // Which lights are lamps you can see, now that what glows round them is read.
    pthread_mutex_lock(&lock);
    if (map == m)
        for (int i = 0; i < m->nlights; i++)
            if (m->light_src[i] < w->nlights) m->lights[i].fixture = w->lights[m->light_src[i]].fixture;
    pthread_mutex_unlock(&lock);
    if (bl_shadow_note_map) bl_shadow_note_map(w, host_path);
    if (ue_scene_note_world) ue_scene_note_world(w);
    if (bl_audio_note_map) bl_audio_note_map(w, host_path);
    bl_map_note(w, host_path);
    bl_map_file_done(file);
}

// For tools built without the renderer (tests/bsp_check): the surfaces are not kept.
__attribute__((weak)) void bl_map_note(struct bl_bsp_world *w, const char *host_path)
{
    (void)host_path;
    bl_bsp_world_free(w);
}

static int leaf_at(const struct map *m, const float p[3])
{
    int i = 0;
    for (int guard = 0; i >= 0 && guard < 4096; guard++) {
        if (i >= m->nnodes) return -1;
        const struct plane *pl = &m->planes[m->nodes[i].plane];
        float d = pl->n[0] * p[0] + pl->n[1] * p[1] + pl->n[2] * p[2] - pl->d;
        i = m->nodes[i].child[d < 0];
    }
    i = -1 - i;
    return i >= 0 && i < m->nleaves ? i : -1;
}

// Whether cluster `to` is in the potentially visible set of cluster `from`.
static int sees(const struct map *m, int from, int to)
{
    if (!m->vis || from < 0 || to < 0 || from >= m->nclusters || to >= m->nclusters) return 1;
    int ofs = rd32(m->vis + 4 + 8 * from);
    if (ofs <= 0 || ofs >= m->vis_len) return 1;
    // Run-length coded: a zero byte is followed by how many zero bytes it stands for.
    int bit = to, c = 0;
    for (const uint8_t *p = m->vis + ofs; c < m->nclusters && p < m->vis + m->vis_len; p++) {
        if (*p == 0) {
            if (p + 1 >= m->vis + m->vis_len) return 0;
            c += 8 * p[1], p++;
            if (bit < c) return 0;
            continue;
        }
        if (bit < c + 8) return (*p >> (bit - c)) & 1;
        c += 8;
    }
    return 0;
}

// Whether the line from a to b stays out of solid space.
static int clear_line(const struct map *m, int node, const float a[3], const float b[3], int depth)
{
    if (depth > 256) return 1;
    if (node < 0) {
        int l = -1 - node;
        return l >= m->nleaves || !(m->leaves[l].contents & 1);  // CONTENTS_SOLID
    }
    if (node >= m->nnodes) return 1;
    const struct plane *pl = &m->planes[m->nodes[node].plane];
    float da = pl->n[0] * a[0] + pl->n[1] * a[1] + pl->n[2] * a[2] - pl->d;
    float db = pl->n[0] * b[0] + pl->n[1] * b[1] + pl->n[2] * b[2] - pl->d;
    if (da >= 0 && db >= 0) return clear_line(m, m->nodes[node].child[0], a, b, depth + 1);
    if (da < 0 && db < 0) return clear_line(m, m->nodes[node].child[1], a, b, depth + 1);
    float t = da / (da - db), mid[3];
    for (int k = 0; k < 3; k++) mid[k] = a[k] + (b[k] - a[k]) * t;
    int side = da < 0;
    return clear_line(m, m->nodes[node].child[side], a, mid, depth + 1) &&
           clear_line(m, m->nodes[node].child[!side], mid, b, depth + 1);
}

int bl_bsp_lights(const float cam[3], struct bl_light *out, int max)
{
    pthread_mutex_lock(&lock);
    struct map *m = map;
    if (!m || !m->nnodes || max <= 0) {
        pthread_mutex_unlock(&lock);
        return 0;
    }
    int cl = leaf_at(m, cam);
    int cluster = cl >= 0 ? m->leaves[cl].cluster : -1;
    // A light seen past a wall still lights the air on this side, a little: 0.3.
    float best[64];
    if (max > 64) max = 64;
    int n = 0;
    for (int i = 0; i < m->nlights; i++) {
        struct bl_light *l = &m->lights[i];
        float v[3] = {l->pos[0] - cam[0], l->pos[1] - cam[1], l->pos[2] - cam[2]};
        float d2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
        float target = 0, in = 0;
        if (d2 < 3000.0f * 3000.0f && sees(m, cluster, m->light_cluster[i])) {
            in = 1;
            // The light's origin may sit just inside its fitting: start the line a little
            // towards the camera.
            float d = sqrtf(d2), s = d > 8 ? 4 / d : 0, p[3];
            for (int k = 0; k < 3; k++) p[k] = l->pos[k] - v[k] * s;
            target = clear_line(m, 0, p, cam, 0) ? 1 : 0.3f;
        }
        l->vis += (target - l->vis) * 0.15f;
        l->seen += (in - l->seen) * 0.15f;
        if (l->seen < 0.01f) continue;
        // Ranked by how much it lights here, not how much of it the camera sees: the
        // characters' light takes the list as well.
        float c = fmaxf(l->color[0], fmaxf(l->color[1], l->color[2])) * l->seen;
        float score = c / (l->att[0] + l->att[1] * sqrtf(d2) + l->att[2] * d2 + 1);
        // Kept sorted, brightest first.
        int j = n < max ? n++ : max;
        if (j == max && score <= best[max - 1]) continue;
        if (j == max) j = max - 1;
        while (j > 0 && best[j - 1] < score) out[j] = out[j - 1], best[j] = best[j - 1], j--;
        out[j] = *l, best[j] = score;
    }
    pthread_mutex_unlock(&lock);
    return n;
}

// --- the map's surfaces, for the lighting rebake ----------------------------------------
//
// VBSP 17 as Bloodlines has it differs from later Source versions' in the faces: 104 bytes, with
// eight light styles and eight day and night bytes (and a per-style mean colour) where
// later Source versions have four styles in 56 bytes. Maps compiled again for the Unofficial Patch
// hold each face's mean colour per style just before its samples (lightofs), as later Source
// versions' do; the original maps do not (world->means says which, from the lump's size).
//
// Displacements as later Source versions': 176 bytes each (lump 26: the start position, the first
// of its points in lump 33, the first triangle, the power), points 20 bytes (a direction,
// a distance, alpha). Its face's four corners, from the one at the start position: rows
// of 2^power + 1 points run from corner 0 to corner 1 (and 3 to 2), each from the first
// edge to the second, as the map compiler built them; a point is that place on the face
// plus its direction times its distance. The lightmap is laid over the grid: across (s)
// from corner 0 to corner 3, down (t) from corner 0 to corner 1, size + 1 luxels each way.

static struct bl_bsp_world *read_and_load(const char *path, int props, char *err, int errlen)
{
    long size = 0;
    const uint8_t *d = bl_map_file(path, &size);
    if (!d) {
        snprintf(err, (size_t)errlen, "cannot read %s", path);
        return NULL;
    }
    struct bl_bsp_world *w = world_load(path, d, size, props, err, errlen);
    bl_map_file_done(d);
    return w;
}

struct bl_bsp_world *bl_bsp_world_load(const char *path, char *err, int errlen)
{
    return read_and_load(path, 1, err, errlen);
}

struct bl_bsp_world *bl_bsp_world_load_no_props(const char *path, char *err, int errlen)
{
    return read_and_load(path, 0, err, errlen);
}

static struct bl_bsp_world *world_load(const char *path, const uint8_t *d, long size, int props, char *err, int errlen)
{
    if (size <= 1036 || memcmp(d, "VBSP", 4) || rd32(d + 4) != 17) {
        snprintf(err, (size_t)errlen, "%s: not a version 17 VBSP", path);
        return NULL;
    }
    const uint8_t *lump[64];
    int len[64];
    for (int i = 0; i < 64; i++) {
        int ofs = rd32(d + 8 + 16 * i), n = rd32(d + 12 + 16 * i);
        if (ofs < 0 || n < 0 || (long)ofs + n > size) ofs = 0, n = 0;
        lump[i] = d + ofs, len[i] = n;
    }
    struct bl_bsp_world *w = calloc(1, sizeof *w);
    const char *slash = strrchr(path, '/');
    snprintf(w->name, sizeof w->name, "%s", slash ? slash + 1 : path);
    int nplanes = len[1] / 20, nedges = len[12] / 4, nsurf = len[13] / 4;
    w->nverts = len[3] / 12;
    w->verts = calloc((size_t)w->nverts + 1, sizeof *w->verts);
    for (int i = 0; i < w->nverts; i++)
        for (int k = 0; k < 3; k++) w->verts[i][k] = rdf(lump[3] + 12 * i + 4 * k);
    w->ntexinfo = len[6] / 72;
    w->texinfo = calloc((size_t)w->ntexinfo + 1, sizeof *w->texinfo);
    for (int i = 0; i < w->ntexinfo; i++) {
        const uint8_t *p = lump[6] + 72 * i;
        for (int k = 0; k < 8; k++) (&w->texinfo[i].tex[0][0])[k] = rdf(p + 4 * k), (&w->texinfo[i].lm[0][0])[k] = rdf(p + 32 + 4 * k);
        w->texinfo[i].flags = rd32(p + 64), w->texinfo[i].texdata = rd32(p + 68);
    }
    // Texture data: reflectivity, the name's place in the string table (lumps 44 and 43),
    // size, view size.
    w->ntexdata = len[2] / 32;
    w->texdata = calloc((size_t)w->ntexdata + 1, sizeof *w->texdata);
    for (int i = 0; i < w->ntexdata; i++) {
        const uint8_t *p = lump[2] + 32 * i;
        struct bl_bsp_texdata *t = &w->texdata[i];
        for (int k = 0; k < 3; k++) t->reflectivity[k] = rdf(p + 4 * k);
        t->width = rd32(p + 16), t->height = rd32(p + 20);
        int s = rd32(p + 12);
        if (s >= 0 && s < len[44] / 4) {
            int ofs = rd32(lump[44] + 4 * s);
            if (ofs >= 0 && ofs < len[43])
                snprintf(t->name, sizeof t->name, "%.*s", (int)strnlen((const char *)lump[43] + ofs, (size_t)(len[43] - ofs)),
                         (const char *)lump[43] + ofs);
        }
    }
    // Models: mins, maxs, origin, head node, first face, face count.
    w->nmodels = len[14] / 48;
    w->nfaces = len[7] / 104;
    w->faces = calloc((size_t)w->nfaces + 1, sizeof *w->faces);
    w->index = calloc((size_t)nsurf + 1, sizeof *w->index);
    for (int m = 0; m < w->nmodels; m++) {
        int first = rd32(lump[14] + 48 * m + 40), n = rd32(lump[14] + 48 * m + 44);
        for (int i = first; i >= 0 && i < (long)first + n && i < w->nfaces; i++) w->faces[i].model = m;
    }
    // Brush entities stand where their entity's origin says ("model" "*N"); their faces
    // are in the model's own space.
    float (*mo)[3] = calloc((size_t)w->nmodels + 1, sizeof *mo);
    float (*glows)[3] = NULL;  // the glow sprites (env_sprite, a glow material), for the lights' fixtures
    int nglows = 0;
    w->model_class = calloc((size_t)w->nmodels + 1, sizeof *w->model_class);
    if (w->nmodels) snprintf(w->model_class[0], sizeof w->model_class[0], "worldspawn");
    for (const char *e = (const char *)lump[0], *end = e + len[0]; e < end;) {
        const char *open = memchr(e, '{', (size_t)(end - e)), *close = open ? memchr(open, '}', (size_t)(end - open)) : NULL;
        if (!close) break;
        int model = -1, glow = 0;
        float o[3] = {0};
        char cls[32] = "";
        for (const char *k = open + 1; k < close;) {
            const char *q[4];
            int n = 0;
            for (const char *c = k; c < close && n < 4; c++)
                if (*c == '"') q[n++] = c;
            if (n < 4) break;
            int kl = (int)(q[1] - q[0] - 1);
            if (kl == 5 && !memcmp(q[0] + 1, "model", 5) && q[2][1] == '*') model = atoi(q[2] + 2);
            if (kl == 5 && !memcmp(q[0] + 1, "model", 5))
                for (const char *c = q[2] + 1; c + 4 <= q[3]; c++) glow |= !strncasecmp(c, "glow", 4);
            if (kl == 6 && !memcmp(q[0] + 1, "origin", 6)) sscanf(q[2] + 1, "%f %f %f", &o[0], &o[1], &o[2]);
            if (kl == 9 && !memcmp(q[0] + 1, "classname", 9)) snprintf(cls, sizeof cls, "%.*s", (int)(q[3] - q[2] - 1), q[2] + 1);
            k = q[3] + 1;
        }
        if (model > 0 && model < w->nmodels) memcpy(mo[model], o, sizeof o), memcpy(w->model_class[model], cls, sizeof cls);
        if (glow && !strcmp(cls, "env_sprite")) glows = realloc(glows, sizeof *glows * (size_t)(nglows + 1)), memcpy(glows[nglows++], o, sizeof o);
        e = close + 1;
    }
    for (int i = 0; i < w->nfaces; i++) {
        const uint8_t *p = lump[7] + 104 * i;
        struct bl_bsp_face *fc = &w->faces[i];
        // The face's own plane, facing the way it does (planes come in pairs); the side
        // byte is its node's, not its own.
        int plane = (uint16_t)rd16(p + 32);
        if (plane < nplanes) {
            for (int k = 0; k < 3; k++) fc->normal[k] = rdf(lump[1] + 20 * plane + 4 * k);
            fc->dist = rdf(lump[1] + 20 * plane + 12);
        }
        int firstedge = rd32(p + 36), numedges = rd16(p + 40);
        fc->first = w->nindex;
        // w->index holds nsurf entries: faces whose edge ranges overlap (a damaged map) stop there.
        for (int e = 0; e < numedges && firstedge >= 0 && firstedge + e < nsurf && w->nindex < nsurf; e++) {
            int se = rd32(lump[13] + 4 * (firstedge + e)), ed = se < 0 ? -se : se;
            if (ed >= nedges) continue;
            int v = (uint16_t)rd16(lump[12] + 4 * ed + (se < 0 ? 2 : 0));
            if (v < w->nverts) w->index[w->nindex++] = v;
        }
        fc->count = w->nindex - fc->first;
        fc->texinfo = rd16(p + 42);
        if (fc->texinfo >= w->ntexinfo) fc->texinfo = -1;
        fc->disp = rd16(p + 44);
        memcpy(fc->styles, p + 48, 8);
        for (int k = 0; k < 8; k++) fc->nstyles += fc->styles[k] != 255;
        fc->lightofs = rd32(p + 72);
        if (fc->lightofs >= 0) fc->lightofs /= 4;
        fc->area = rdf(p + 76);
        fc->mins[0] = rd32(p + 80), fc->mins[1] = rd32(p + 84);
        fc->size[0] = rd32(p + 88), fc->size[1] = rd32(p + 92);
        fc->bumped = fc->texinfo >= 0 && (w->texinfo[fc->texinfo].flags & 0x800);
        memcpy(fc->origin, mo[fc->model], sizeof fc->origin);
    }
    free(mo);
    int ndisp = len[26] / 176, nraw = len[33] / 20;
    for (int i = 0; i < w->nfaces; i++) {
        struct bl_bsp_face *fc = &w->faces[i];
        if (fc->disp < 0 || fc->disp >= ndisp || fc->count != 4) continue;
        const uint8_t *q = lump[26] + 176 * fc->disp;
        int first = rd32(q + 12), power = rd32(q + 20), n = (1 << (power & 7)) + 1;
        if (power < 2 || power > 4 || first < 0 || first + n * n > nraw) continue;
        float c[4][3], best = 1e30f;
        int start = 0;
        for (int k = 0; k < 4; k++) {
            float d2 = 0;
            for (int a = 0; a < 3; a++) c[k][a] = w->verts[w->index[fc->first + k]][a], d2 += (c[k][a] - rdf(q + 4 * a)) * (c[k][a] - rdf(q + 4 * a));
            if (d2 < best) best = d2, start = k;
        }
        w->dverts = realloc(w->dverts, sizeof *w->dverts * (size_t)(w->ndverts + n * n));
        fc->dfirst = w->ndverts, fc->dside = n;
        const float *p0 = c[start], *p1 = c[(start + 1) & 3], *p2 = c[(start + 2) & 3], *p3 = c[(start + 3) & 3];
        for (int r = 0; r < n; r++)
            for (int k = 0; k < n; k++) {
                float u = (float)r / (float)(n - 1), v = (float)k / (float)(n - 1);
                const uint8_t *dv = lump[33] + 20 * (first + r * n + k);
                struct bl_bsp_dvert *o = &w->dverts[w->ndverts++];
                for (int a = 0; a < 3; a++) {
                    float e0 = p0[a] + (p1[a] - p0[a]) * u, e1 = p3[a] + (p2[a] - p3[a]) * u;
                    o->pos[a] = e0 + (e1 - e0) * v + rdf(dv + 4 * a) * rdf(dv + 12);
                }
                o->lux[0] = v * (float)fc->size[0], o->lux[1] = u * (float)fc->size[1];
            }
    }
    w->nlights = len[15] / 88;
    w->lights = calloc((size_t)w->nlights + 1, sizeof *w->lights);
    for (int i = 0; i < w->nlights; i++) {
        const uint8_t *p = lump[15] + 88 * i;
        struct bl_bsp_worldlight *l = &w->lights[i];
        for (int k = 0; k < 3; k++)
            l->origin[k] = rdf(p + 4 * k), l->intensity[k] = rdf(p + 12 + 4 * k), l->normal[k] = rdf(p + 24 + 4 * k);
        l->cluster = rd32(p + 36), l->type = rd32(p + 40), l->style = rd32(p + 44);
        l->stopdot = rdf(p + 48), l->stopdot2 = rdf(p + 52), l->exponent = rdf(p + 56), l->radius = rdf(p + 60);
        for (int k = 0; k < 3; k++) l->att[k] = rdf(p + 64 + 4 * k);
        l->flags = rd32(p + 76), l->texinfo = rd32(p + 80), l->owner = rd32(p + 84);
        for (int j = 0; j < nglows && !l->fixture; j++) {
            float d2 = 0;
            for (int k = 0; k < 3; k++) d2 += (glows[j][k] - l->origin[k]) * (glows[j][k] - l->origin[k]);
            l->fixture = d2 < BL_FIXTURE_REACH * BL_FIXTURE_REACH ? 1 : 0;
        }
        int at = glow_of((const float (*)[3])glows, nglows, l->origin, l->type == 2, l->normal);
        memcpy(l->bulb, at >= 0 ? glows[at] : l->origin, sizeof l->bulb);
    }
    free(glows);
    // Mean colours before each face's samples, or not: whichever fills the lump exactly.
    long plain = 0, styles = 0;
    for (int i = 0; i < w->nfaces; i++)
        if (w->faces[i].lightofs >= 0 && w->faces[i].texinfo >= 0) {
            const struct bl_bsp_face *fc = &w->faces[i];
            plain += (long)(fc->size[0] + 1) * (fc->size[1] + 1) * fc->nstyles * (fc->bumped ? 4 : 1);
            styles += fc->nstyles;
        }
    w->means = plain + styles == len[8] / 4;
    w->nsamples = len[8] / 4;
    w->lighting = malloc((size_t)len[8] + 4);
    memcpy(w->lighting, lump[8], (size_t)len[8]);
    if (props) {
        w->props = bl_props_load(path, d, size, w->props_err, sizeof w->props_err);
        w->glow = bl_props_glow(path, d, size);
        const char **names = calloc((size_t)w->ntexdata + 1, sizeof *names);
        uint8_t *see = calloc((size_t)w->ntexdata + 1, 1);
        char (*base)[128] = calloc((size_t)w->ntexdata + 1, sizeof *base);
        for (int i = 0; i < w->ntexdata; i++) names[i] = w->texdata[i].name;
        bl_materials_see_through(path, names, w->ntexdata, see, base);
        for (int i = 0; i < w->ntexdata; i++) {
            struct bl_bsp_texdata *t = &w->texdata[i];
            t->see_through = see[i] & 1, t->glow = see[i] & 2 ? 1 : see[i] & 4 ? 2 : 0;
            memcpy(t->texture, base[i], sizeof t->texture);
            t->glow_texture = -1;
            if (t->glow && t->texture[0] && w->glow) {
                char name[160];
                snprintf(name, sizeof name, "materials/%s", t->texture);
                t->glow_texture = bl_glow_texture(w->glow, name);
            }
        }
        free(names), free(see), free(base);
        if (w->glow) bl_glow_read(w->glow, path);
        // Lights by something that glows have a fixture too: the props' glowing parts, the
        // world's glowing faces.
        const float r2 = BL_FIXTURE_REACH * BL_FIXTURE_REACH;
        for (int i = 0; i < w->nlights; i++) {
            struct bl_bsp_worldlight *l = &w->lights[i];
            for (int t = 0; w->glow && t < w->glow->ntris && !l->fixture; t++)
                for (int c = 0; c < 3 && !l->fixture; c++) {
                    const float *p = w->glow->tris[t][c];
                    l->fixture = (p[0] - l->origin[0]) * (p[0] - l->origin[0]) + (p[1] - l->origin[1]) * (p[1] - l->origin[1]) +
                                 (p[2] - l->origin[2]) * (p[2] - l->origin[2]) < r2 ? 2 : 0;
                }
            for (int f = 0; f < w->nfaces && !l->fixture; f++) {
                const struct bl_bsp_face *fc = &w->faces[f];
                if (fc->texinfo < 0) continue;
                int td = w->texinfo[fc->texinfo].texdata;
                if (td < 0 || td >= w->ntexdata || !w->texdata[td].glow) continue;
                for (int c = 0; c < fc->count && !l->fixture; c++) {
                    const float *v = w->verts[w->index[fc->first + c]];
                    float d2 = 0;
                    for (int k = 0; k < 3; k++) d2 += (v[k] + fc->origin[k] - l->origin[k]) * (v[k] + fc->origin[k] - l->origin[k]);
                    l->fixture = d2 < r2 ? 3 : 0;
                }
            }
        }
    } else snprintf(w->props_err, sizeof w->props_err, "not read (not needed)");
    w->nplanes = nplanes, w->nnodes = len[5] / 32, w->nleaves = len[10] / 32;
    w->planes = calloc((size_t)w->nplanes + 1, sizeof *w->planes);
    w->nodes = calloc((size_t)w->nnodes + 1, sizeof *w->nodes);
    w->leaves = calloc((size_t)w->nleaves + 1, sizeof *w->leaves);
    for (int i = 0; i < w->nplanes; i++)
        for (int k = 0; k < 4; k++) w->planes[i][k] = rdf(lump[1] + 20 * i + 4 * k);
    for (int i = 0; i < w->nnodes; i++) {
        const uint8_t *p = lump[5] + 32 * i;
        w->nodes[i][0] = rd32(p), w->nodes[i][1] = rd32(p + 4), w->nodes[i][2] = rd32(p + 8);
        if (w->nodes[i][0] < 0 || w->nodes[i][0] >= w->nplanes) w->nodes[i][0] = 0;
    }
    for (int i = 0; i < w->nleaves; i++) w->leaves[i][0] = rd32(lump[10] + 32 * i), w->leaves[i][1] = rd16(lump[10] + 32 * i + 4);
    return w;
}

void bl_bsp_world_free(struct bl_bsp_world *w)
{
    if (!w) return;
    free(w->verts), free(w->index), free(w->faces), free(w->texinfo), free(w->texdata), free(w->lights), free(w->lighting);
    free(w->dverts), free(w->model_class);
    bl_props_free(w->props);
    bl_glow_free(w->glow);
    free(w->planes), free(w->nodes), free(w->leaves);
    free(w);
}

int bl_bsp_world_open(const struct bl_bsp_world *w, const float p[3])
{
    int i = 0;
    for (int guard = 0; i >= 0 && guard < 4096; guard++) {
        if (i >= w->nnodes) return 0;
        const float *pl = w->planes[w->nodes[i][0]];
        i = w->nodes[i][1 + (pl[0] * p[0] + pl[1] * p[1] + pl[2] * p[2] - pl[3] < 0)];
    }
    i = -1 - i;
    return i >= 0 && i < w->nleaves && !(w->leaves[i][0] & 1) && w->leaves[i][1] >= 0;
}

static int by_lightofs(const void *a, const void *b)
{
    const int *x = a, *y = b;
    return x[0] < y[0] ? -1 : x[0] > y[0];
}

int bl_bsp_world_check(const struct bl_bsp_world *w, char *buf, int len)
{
    int lit = 0, bumped = 0, bad_range = 0, bad_luxel = 0, overlap = 0, disp = 0, ntype[6] = {0};
    long samples = 0;
    float worst = 0;  // the farthest a corner falls outside its lightmap, in luxels
    int *spans = malloc(sizeof(int) * 2 * ((size_t)w->nfaces + 1));
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        disp += f->disp >= 0;
        if (f->lightofs < 0 || f->texinfo < 0) continue;
        if (f->size[0] < 0 || f->size[1] < 0 || f->size[0] > 4096 || f->size[1] > 4096) {
            bad_range++;
            continue;
        }
        int n = (f->size[0] + 1) * (f->size[1] + 1) * f->nstyles * (f->bumped ? 4 : 1);
        // The mean colours (one per style) come just before the samples, in some maps.
        int before = w->means ? f->nstyles : 0;
        if (f->lightofs < before || f->lightofs + n > w->nsamples) {
            bad_range++;
            continue;
        }
        spans[2 * lit] = f->lightofs - before, spans[2 * lit + 1] = f->lightofs + n;
        lit++, bumped += f->bumped, samples += n;
        if (f->disp >= 0) continue;  // a displacement's lightmap follows its grid, not the texinfo
        const struct bl_bsp_texinfo *t = &w->texinfo[f->texinfo];
        float out = 0;
        for (int c = 0; c < f->count; c++) {
            const float *v = w->verts[w->index[f->first + c]];
            for (int k = 0; k < 2; k++) {
                float s = v[0] * t->lm[k][0] + v[1] * t->lm[k][1] + v[2] * t->lm[k][2] + t->lm[k][3] - (float)f->mins[k];
                out = fmaxf(out, fmaxf(-s, s - (float)f->size[k]));
            }
        }
        worst = fmaxf(worst, out);
        bad_luxel += out > 0.5f;  // half a luxel: vrad's rounding of the mins
    }
    qsort(spans, (size_t)lit, 2 * sizeof(int), by_lightofs);
    for (int i = 1; i < lit; i++) overlap += spans[2 * i] < spans[2 * i - 1];
    long used = 0;
    for (int i = 0; i < lit; i++) used += spans[2 * i + 1] - spans[2 * i];
    free(spans);
    for (int i = 0; i < w->nlights; i++)
        if (w->lights[i].type >= 0 && w->lights[i].type < 6) ntype[w->lights[i].type]++;
    int ntris = 0;
    for (int i = 0; i < w->nfaces; i++) ntris += w->faces[i].count > 2 ? w->faces[i].count - 2 : 0;
    snprintf(buf, (size_t)len,
             "%s: %d faces (%d lit, %d bumped, %d displacements), %d triangles, %d vertices, %d textures, %d models; "
             "%d lights (%d point, %d spot, %d surface, %d sun, %d sky); lightmaps %ld of %d samples used, "
             "%d out of range, %d overlapping, %d with a corner outside (worst %.2f luxels)%s; ",
             w->name, w->nfaces, lit, bumped, disp, ntris, w->nverts, w->ntexdata, w->nmodels, w->nlights, ntype[1],
             ntype[2], ntype[0], ntype[3], ntype[5], used, w->nsamples, bad_range, overlap, bad_luxel, worst,
             w->means ? ", mean colours before each face's" : "");
    size_t at = strlen(buf);
    if (w->props)
        snprintf(buf + at, (size_t)len - at, "%d static props, %d casting shadows, %d of those read (%d as boxes, %d by their visible mesh), %d triangles",
                 w->props->nprops, w->props->nshadow, w->props->nfound, w->props->nbox, w->props->nmesh, w->props->ntris);
    else
        snprintf(buf + at, (size_t)len - at, "static props: %s", w->props_err);
    return bad_range + overlap + bad_luxel + !w->props;
}
