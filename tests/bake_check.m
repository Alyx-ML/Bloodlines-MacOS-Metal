// Checks maps' shipped bakes (build/lightmaps, tests/bake_maps) without the game or the GPU:
// each one is there and made from the map as it is (bl_bake_shipped), and its light against
// the map's own steady lightmaps (style 0), face by face. Prints a line per map and, under it, what looks
// wrong; a summary at the end. World faces hidden inside brushes (bl_bsp_world_open finds no
// open space in front of them) are left out. Exits 1 when a map has no usable bake.
//   bake_check <map.bsp>...
// Flags:
//   missing      no bake, or one not made from the map as it is
//   brightness   the median face (of those lit in the map's lightmaps) under 0.6 or over 1.6
//                times as bright as there (by area, a few huge faces would decide it)
//   black face   a face of 256 square units or more, clearly lit in the map's lightmaps (0.1
//                and up), with under a twentieth of that light
//   hot face     the same with over 6 times that light
//   speckles     luxels over 4 times as bright as the 8 round them (and brighter by 0.05):
//                noise the denoiser left
//   clipped      luxels at the packed format's ceiling
// Each black face gets the likeliest cause:
//   skybox       in the 3D skybox (the clusters the sky_camera's can see, and so on)
//   styled       the lights that could reach it (unshadowed) are mostly ones with a style
//                (switching or flickering), which the bake leaves out
//   shadowed     steady lights could reach it: the bake's shadows block what 2004's did not
//   no source    no light could reach it at all; 2004 lit it from something not in the lights
//   (built by tools/build_tests.sh into build/tests/)
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bl_bsp.h"
#include "lm_bake.h"

static float luma(const float c[3]) { return 0.299f * c[0] + 0.587f * c[1] + 0.114f * c[2]; }

static int rd32(const uint8_t *p) { return (int)(p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24); }

// The cluster of the leaf p is in (-1: solid, or none).
static int cluster_at(const struct bl_bsp_world *w, const float p[3])
{
    int i = 0;
    for (int guard = 0; i >= 0 && guard < 4096; guard++) {
        if (i >= w->nnodes) return -1;
        const float *pl = w->planes[w->nodes[i][0]];
        i = w->nodes[i][1 + (pl[0] * p[0] + pl[1] * p[1] + pl[2] * p[2] - pl[3] < 0)];
    }
    i = -1 - i;
    return i >= 0 && i < w->nleaves ? w->leaves[i][1] : -1;
}

// The 3D skybox's clusters: those the sky_camera's cluster can see. sky NULL where the map
// has none.
static uint8_t *skybox_clusters(const char *path, const struct bl_bsp_world *w, int *ncl)
{
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    fseek(fp, 0, SEEK_END);
    long size = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    uint8_t *d = malloc((size_t)size);
    uint8_t *sky = NULL;
    if (fread(d, 1, (size_t)size, fp) == (size_t)size) {
        int eo = rd32(d + 8), el = rd32(d + 12), vo = rd32(d + 8 + 16 * 4), vl = rd32(d + 8 + 16 * 4 + 4);
        char *ents = malloc((size_t)el + 1);
        memcpy(ents, d + eo, (size_t)el), ents[el] = 0;
        char *cam = strstr(ents, "\"sky_camera\"");
        float o[3];
        if (cam && vl > 4) {
            char *start = cam, *end = cam;
            while (start > ents && *start != '{') start--;
            while (*end && *end != '}') end++;
            char *org = strstr(start, "\"origin\"");
            if (org && org < end && sscanf(org + 8, " \"%f %f %f\"", &o[0], &o[1], &o[2]) == 3) {
                int from = cluster_at(w, o), n = rd32(d + vo);
                if (from >= 0 && from < n) {
                    // Every cluster the camera's can see, and every one those can, and so
                    // on: the skybox is sealed off from the map, so this stays inside it.
                    sky = calloc((size_t)n, 1), *ncl = n;
                    int *todo = malloc(sizeof(int) * (size_t)n), nt = 0;
                    sky[from] = 1, todo[nt++] = from;
                    while (nt) {
                        int at = todo[--nt];
                        const uint8_t *v = d + vo + rd32(d + vo + 4 + 8 * at);  // run-length PVS
                        for (int c = 0; c < n && v < d + vo + vl; v++) {
                            if (*v == 0) {
                                c += 8 * v[1], v++;
                                continue;
                            }
                            for (int bit = 0; bit < 8 && c < n; bit++, c++)
                                if ((*v >> bit & 1) && !sky[c]) sky[c] = 1, todo[nt++] = c;
                        }
                    }
                    free(todo);
                }
            }
        }
        free(ents);
    }
    free(d), fclose(fp);
    return sky;
}

// The light the steady (style 0) and the other lights could give a point facing n, as the
// bake reckons it, without shadows.
static void reach(const struct bl_bsp_world *w, const float p[3], const float n[3], double *steady, double *styled)
{
    *steady = *styled = 0;
    for (int i = 0; i < w->nlights; i++) {
        const struct bl_bsp_worldlight *L = &w->lights[i];
        if (L->type == 4 || L->type == 5) continue;
        float d[3], dist = 1e5f, fall = 1, c;
        if (L->type == 3) {
            for (int j = 0; j < 3; j++) d[j] = -L->normal[j];
        } else {
            for (int j = 0; j < 3; j++) d[j] = L->origin[j] - p[j];
            float len = sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            if (len < 1e-3f) continue;
            for (int j = 0; j < 3; j++) d[j] /= len;
            dist = len > 1 ? len : 1;
            if (L->radius > 0 && dist > L->radius) continue;
            float d2 = -(d[0] * L->normal[0] + d[1] * L->normal[1] + d[2] * L->normal[2]);
            if (L->type == 0) {
                if (d2 <= 0.001f) continue;
                fall = d2 / (dist * dist);
            } else {
                float a0 = L->att[0], a1 = L->att[1], a2 = L->att[2];
                if (a0 <= 0 && a1 <= 0 && a2 <= 0) a2 = 1;
                fall = 1 / fmaxf(a0 + a1 * dist + a2 * dist * dist, 1e-6f);
                if (L->type == 2) {
                    if (d2 <= L->stopdot2) continue;
                    fall *= d2;
                    if (d2 <= L->stopdot) {
                        float t = (d2 - L->stopdot2) / (L->stopdot - L->stopdot2);
                        fall *= L->exponent != 0 && L->exponent != 1 ? powf(t, L->exponent) : t;
                    }
                }
            }
        }
        c = d[0] * n[0] + d[1] * n[1] + d[2] * n[2];
        if (c <= 0) continue;
        double e = luma(L->intensity) * fall * c;
        *(L->style ? styled : steady) += e;
    }
}

// A world face with no open space in front of it (its middle and points towards its corners,
// 2 units out): hidden inside a brush, never seen. Brush entities' faces are taken as seen.
static int hidden(const struct bl_bsp_world *w, const struct bl_bsp_face *f)
{
    if (f->model || f->count < 3) return 0;
    float c[3] = {0, 0, 0};
    for (int k = 0; k < f->count; k++)
        for (int j = 0; j < 3; j++) c[j] += w->verts[w->index[f->first + k]][j] / (float)f->count;
    for (int k = -1; k < f->count; k++) {
        float p[3];
        for (int j = 0; j < 3; j++)
            p[j] = (k < 0 ? c[j] : c[j] + 0.8f * (w->verts[w->index[f->first + k]][j] - c[j])) + 2.0f * f->normal[j];
        if (bl_bsp_world_open(w, p)) return 0;
    }
    return 1;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: %s <map.bsp>...\n", argv[0]);
            return 2;
        }
        int nmaps = 0, nmissing = 0, nflagged = 0;
        for (int m = 1; m < argc; m++) {
            char err[512], path[1200];
            const char *name = strrchr(argv[m], '/') ? strrchr(argv[m], '/') + 1 : argv[m];
            nmaps++;
            struct bl_bsp_world *w = bl_bsp_world_load_no_props(argv[m], err, sizeof err);
            if (!w) {
                printf("%s: MISSING map: %s\n", name, err);
                nmissing++;
                continue;
            }
            struct bl_bake *b = bl_bake_shipped(argv[m], w, path, sizeof path);
            if (!b) {
                printf("%s: MISSING bake (%s)\n", name, path);
                nmissing++;
                bl_bsp_world_free(w);
                continue;
            }
            int ncl = 0, why[4] = {0};
            uint8_t *sky = skybox_clusters(argv[m], w, &ncl);
            static const char *const whys[4] = {"skybox", "styled", "shadowed", "no source"};
            int nr = 0;
            float *ratios = malloc(sizeof(float) * ((size_t)w->nfaces + 1));
            int black = 0, hot = 0, speckles = 0, clipped = 0, nhidden = 0;
            char notes[4096] = "";
            size_t nl = 0;
            for (int i = 0; i < w->nfaces; i++) {
                const struct bl_bsp_face *f = &w->faces[i];
                const struct bl_bake_face *bf = &b->faces[i];
                if (bf->offset < 0) continue;
                // Hidden: no open space in front, or not a glimmer of light anywhere on it
                // (inside something whole, as detail brushes, which the tree leaves open,
                // cover faces: the bake gives such a face nothing; seen, bounces would reach it).
                int lit = 0;
                for (int k = 0; k < bf->w * bf->h && !lit; k++)
                    for (int s = 0; s < 4; s++) lit |= (b->light[bf->offset + k][s] & 0x7ffffff) != 0;
                if (!lit || hidden(w, f)) {
                    nhidden++;
                    continue;
                }
                int n =(f->size[0] + 1) * (f->size[1] + 1), nn = bf->w * bf->h;
                // The map's own steady light (style 0; the bake has only that): none where
                // only switching or flickering lights reach the face.
                double o = 0, nw = 0;
                int s0 = -1;
                for (int s = 0; s < f->nstyles && s0 < 0; s++)
                    if (f->styles[s] == 0) s0 = s;
                // Pure red samples are the map compiler's marks for luxels inside solid, not light.
                int nok = 0;
                for (int k = 0; k < n && s0 >= 0; k++) {
                    float c[3];
                    bl_bake_rgbe(w->lighting + 4 * ((size_t)f->lightofs + (size_t)s0 * (f->bumped ? 4 : 1) * n + k), c);
                    if (c[0] > 0 && c[1] == 0 && c[2] == 0) continue;
                    o += luma(c), nok++;
                }
                o = nok ? o / nok : 0;
                float *l = malloc(sizeof(float) * (size_t)nn);
                for (int k = 0; k < nn; k++) {
                    float c[3];
                    for (int s = 0; s < 4; s++) {
                        uint32_t v = b->light[bf->offset + k][s];
                        clipped += v >> 27 == 31 && ((v & 0x1ff) == 0x1ff || (v >> 9 & 0x1ff) == 0x1ff || (v >> 18 & 0x1ff) == 0x1ff);
                    }
                    bl_bake_unpack(b->light[bf->offset + k][0], c);
                    l[k] = luma(c), nw += l[k] / nn;
                }
                for (int y = 1; y + 1 < bf->h; y++)
                    for (int x = 1; x + 1 < bf->w; x++) {
                        float around = 0;
                        for (int dy = -1; dy <= 1; dy++)
                            for (int dx = -1; dx <= 1; dx++)
                                if (dx || dy) around += l[(y + dy) * bf->w + x + dx] / 8;
                        float v = l[y * bf->w + x];
                        speckles += v > 4 * around && v > around + 0.05f;
                    }
                free(l);
                if (o > 0.02) ratios[nr++] = (float)(nw / o);
                if (f->area < 256 || o < 0.02) continue;
                const char *what = nw < o / 20 && o >= 0.1 ? "black face" : nw > o * 6 ? "hot face" : NULL;
                if (!what) continue;
                *(what[0] == 'b' ? &black : &hot) += 1;
                float c[3] = {f->origin[0], f->origin[1], f->origin[2]}, q[3];
                for (int k = 0; k < f->count; k++)
                    for (int j = 0; j < 3; j++) c[j] += w->verts[w->index[f->first + k]][j] / (float)f->count;
                int y = -1;
                if (what[0] == 'b') {
                    for (int j = 0; j < 3; j++) q[j] = c[j] + 2 * f->normal[j];
                    int cl = cluster_at(w, q);
                    double st, sy;
                    reach(w, q, f->normal, &st, &sy);
                    y = sky && cl >= 0 && cl < ncl && sky[cl] ? 0 : sy > st && st < o ? 1 : st > o / 4 ? 2 : 3;
                    why[y]++;
                }
                if (nl < sizeof notes - 300)
                    nl += (size_t)snprintf(notes + nl, sizeof notes - nl, "    %s %d %s at (%.0f %.0f %.0f), area %.0f: old %.3f new %.3f%s%s\n",
                                           what, i, w->texdata[w->texinfo[f->texinfo].texdata].name, c[0], c[1], c[2], f->area, o, nw,
                                           y >= 0 ? ": " : "", y >= 0 ? whys[y] : "");
            }
            qsort_b(ratios, (size_t)nr, sizeof *ratios, ^(const void *a, const void *c) {
                float x = *(const float *)a, y = *(const float *)c;
                return (x > y) - (x < y);
            });
            double ratio = nr ? ratios[nr / 2] : 1;
            free(ratios);
            int bad = ratio < 0.6 || ratio > 1.6 || black || hot || speckles || clipped;
            nflagged += bad;
            printf("%s: %s brightness %.2f, %d luxels, %d black faces, %d hot, %d speckles, %d clipped (%d hidden faces left out)\n",
                   name, bad ? "FLAG" : "ok  ", ratio, b->nluxels, black, hot, speckles, clipped, nhidden);
            if (black)
                printf("    black faces by cause: %d skybox, %d styled, %d shadowed, %d no source\n", why[0], why[1], why[2], why[3]);
            if (notes[0]) fputs(notes, stdout);
            free(sky);
            bl_bake_free(b);
            bl_bsp_world_free(w);
        }
        printf("checked %d maps: %d without a usable bake, %d flagged, %d clean\n", nmaps, nmissing, nflagged,
               nmaps - nmissing - nflagged);
        return nmissing ? 1 : 0;
    }
}
