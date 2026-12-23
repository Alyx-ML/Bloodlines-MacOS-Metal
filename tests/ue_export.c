// Writes a map's surfaces and lights for the Unreal Engine 5 version (unreal/README.md):
// the world's and displacements' visible faces as OBJ meshes, cut into CELL-unit cubes (one
// mesh each, so each gets its own distance field for Lumen, fine enough for thin walls: a
// distance field's detail is spread over its mesh's whole size), each brush entity's (doors,
// lifts, windows) as one mesh in its own space (brush_<model>.obj; brushes.json: its model
// number, class and where it stands, for the plugin to move as the game does), with one
// material slot per texture; the materials (materials.json: texture, how it glows,
// whether light passes), the lights (lights.json: the map compiler's world lights) and the
// decals (decals.json: write_decals). The output is the game's own map: it stays on the
// player's machine (under build/, which git ignores) and is never committed or shipped.
//
// Unreal's space is centimetres (2.54 a unit), x forward, y right (the game's y negated), z
// up. The OBJs are in the game's axes, scaled: Unreal's OBJ importer turns y round itself
// (an OBJ's x, y, z become Unreal's x, -y, z) but keeps each triangle's corner order, which
// then faces the other way, so the triangles are written reversed. The lights are given in
// Unreal's space (ue_pos).
//   (built by tools/build_tests.sh into build/tests/)
//   build/tests/ue_export <game>/Vampire/maps/sm_hub_1.bsp <out dir>
#include "bl_bsp.h"
#include <ctype.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define CELL 1024.0f
#define SCALE 2.54f

// The game's p as an OBJ position (the importer turns y round), and in Unreal's space.
static void out_pos(const float p[3], float o[3])
{
    o[0] = p[0] * SCALE, o[1] = p[1] * SCALE, o[2] = p[2] * SCALE;
}

static void ue_pos(const float p[3], float o[3])
{
    o[0] = p[0] * SCALE, o[1] = -p[1] * SCALE, o[2] = p[2] * SCALE;
}

struct vtx { float p[3], n[3], uv[2]; };
struct tri { struct vtx v[3]; int mat; };
struct cell { int cx, cy, cz, model; struct tri *t; int n, cap; };  // model: 0 the world's, else one brush entity's

static struct cell *cells;
static int ncells, cellcap;

static struct cell *cell_of(const float c[3], int model)
{
    int cx = model ? 0 : (int)floorf(c[0] / CELL), cy = model ? 0 : (int)floorf(c[1] / CELL);
    int cz = model ? 0 : (int)floorf(c[2] / CELL);
    for (int i = 0; i < ncells; i++)
        if (cells[i].cx == cx && cells[i].cy == cy && cells[i].cz == cz && cells[i].model == model) return &cells[i];
    if (ncells == cellcap) cellcap = cellcap ? cellcap * 2 : 16, cells = realloc(cells, sizeof *cells * (size_t)cellcap);
    cells[ncells] = (struct cell){cx, cy, cz, model, NULL, 0, 0};
    return &cells[ncells++];
}

static void add_tri(const struct vtx *a, const struct vtx *b, const struct vtx *c, int mat, int model)
{
    float m[3];
    for (int k = 0; k < 3; k++) m[k] = (a->p[k] + b->p[k] + c->p[k]) / 3;
    struct cell *cl = cell_of(m, model);
    if (cl->n == cl->cap) cl->cap = cl->cap ? cl->cap * 2 : 256, cl->t = realloc(cl->t, sizeof *cl->t * (size_t)cl->cap);
    cl->t[cl->n++] = (struct tri){{*a, *b, *c}, mat};
}

static void uv_of(const struct bl_bsp_world *w, const struct bl_bsp_texinfo *ti, const float p[3], float uv[2])
{
    const struct bl_bsp_texdata *td = &w->texdata[ti->texdata];
    float tw = td->width > 0 ? (float)td->width : 1, th = td->height > 0 ? (float)td->height : 1;
    uv[0] = (p[0] * ti->tex[0][0] + p[1] * ti->tex[0][1] + p[2] * ti->tex[0][2] + ti->tex[0][3]) / tw;
    uv[1] = (p[0] * ti->tex[1][0] + p[1] * ti->tex[1][1] + p[2] * ti->tex[1][2] + ti->tex[1][3]) / th;
}

// Faces not drawn: sky, nodraw, hints, skips, triggers; tool materials; brush entities
// that are never seen (triggers, area portals, occluders).
static int hidden(const struct bl_bsp_world *w, const struct bl_bsp_face *f)
{
    if (f->texinfo < 0 || f->texinfo >= w->ntexinfo) return 1;
    const struct bl_bsp_texinfo *ti = &w->texinfo[f->texinfo];
    if (ti->flags & (0x2 | 0x4 | 0x40 | 0x80 | 0x100 | 0x200)) return 1;
    if (ti->texdata < 0 || ti->texdata >= w->ntexdata) return 1;
    const char *name = w->texdata[ti->texdata].name;
    if (!strncasecmp(name, "tools/", 6)) return 1;
    if (f->model > 0 && f->model < w->nmodels) {
        const char *cls = w->model_class[f->model];
        if (!strncmp(cls, "trigger", 7) || !strcmp(cls, "func_areaportal") || !strcmp(cls, "func_occluder") ||
            !strcmp(cls, "func_viscluster"))
            return 1;
    }
    return 0;
}

static void json_str(FILE *o, const char *s)
{
    fputc('"', o);
    for (; *s; s++) {
        if (*s == '"' || *s == '\\') fputc('\\', o);
        fputc(*s, o);
    }
    fputc('"', o);
}

// The map's decals (infodecal entities: signs, stains, markings painted on its surfaces) as
// the engine puts them down: on the nearest visible face whose plane is within DECAL_NEAR
// units of the decal's point and which the point falls on, its texture's axes as the
// engine's R_DecalComputeBasis gives them (on a floor or ceiling, s along the world's x; on
// a wall, t straight down). decals.json: material, place, normal, s and t axes (Unreal's
// space). Returns how many were placed; *missed counts those with no face.
#define DECAL_NEAR 8.0f
static int write_decals(const char *bsp, const struct bl_bsp_world *w, const char *out, int *missed)
{
    *missed = 0;
    FILE *f = fopen(bsp, "rb");
    if (!f) return 0;
    int32_t lump[2];
    fseek(f, 8, SEEK_SET);
    if (fread(lump, 4, 2, f) != 2) return fclose(f), 0;
    char *ents = calloc((size_t)lump[1] + 1, 1);
    fseek(f, lump[0], SEEK_SET);
    size_t got = fread(ents, 1, (size_t)lump[1], f);
    fclose(f);
    ents[got] = 0;
    char path[1024];
    snprintf(path, sizeof path, "%s/decals.json", out);
    FILE *o = fopen(path, "w");
    fprintf(o, "[\n");
    int n = 0;
    for (char *e = strchr(ents, '{'); e; e = strchr(e, '{')) {
        char *end = strchr(e, '}');
        if (!end) break;
        *end = 0;
        char cls[64] = "", tex[160] = "";
        float p[3] = {0, 0, 0};
        int has_origin = 0;
        for (char *q = e; (q = strchr(q, '"'));) {
            char key[64], val[256];
            if (sscanf(q, "\"%63[^\"]\" \"%255[^\"]\"", key, val) != 2) break;
            if (!strcmp(key, "classname")) snprintf(cls, sizeof cls, "%s", val);
            else if (!strcmp(key, "texture")) snprintf(tex, sizeof tex, "%s", val);
            else if (!strcmp(key, "origin")) has_origin = sscanf(val, "%f %f %f", &p[0], &p[1], &p[2]) == 3;
            // past the value's closing quote
            q = strchr(q + 1, '"'), q = q ? strchr(q + 1, '"') : NULL, q = q ? strchr(q + 1, '"') : NULL;
            if (!q) break;
            q++;
        }
        e = end + 1;
        if (strcmp(cls, "infodecal") || !tex[0] || !has_origin) continue;
        int best = -1;
        float bestd = DECAL_NEAR;
        for (int i = 0; i < w->nfaces; i++) {
            const struct bl_bsp_face *fc = &w->faces[i];
            if (hidden(w, fc)) continue;
            float d = (p[0] - fc->origin[0]) * fc->normal[0] + (p[1] - fc->origin[1]) * fc->normal[1] +
                      (p[2] - fc->origin[2]) * fc->normal[2] - fc->dist;
            if (fabsf(d) > bestd) continue;
            // (the corners go round either way: inside, the point is on the same side of every edge)
            int pos = 0, neg = 0;
            for (int k = 0; k < fc->count; k++) {
                const float *a = w->verts[w->index[fc->first + k]], *b = w->verts[w->index[fc->first + (k + 1) % fc->count]];
                float ed[3], to[3], x[3];
                for (int c = 0; c < 3; c++) ed[c] = b[c] - a[c], to[c] = p[c] - fc->origin[c] - a[c];
                x[0] = ed[1] * to[2] - ed[2] * to[1], x[1] = ed[2] * to[0] - ed[0] * to[2], x[2] = ed[0] * to[1] - ed[1] * to[0];
                float len = sqrtf(ed[0] * ed[0] + ed[1] * ed[1] + ed[2] * ed[2]);
                float side = x[0] * fc->normal[0] + x[1] * fc->normal[1] + x[2] * fc->normal[2];
                pos += side > -len, neg += side < len;  // within a unit of the edge counts as on it
            }
            if (pos == fc->count || neg == fc->count) best = i, bestd = fabsf(d);
        }
        if (best < 0) {
            ++*missed;
            continue;
        }
        const struct bl_bsp_face *fc = &w->faces[best];
        const float *N = fc->normal;
        float d = (p[0] - fc->origin[0]) * N[0] + (p[1] - fc->origin[1]) * N[1] + (p[2] - fc->origin[2]) * N[2] - fc->dist;
        float on[3] = {p[0] - N[0] * d, p[1] - N[1] * d, p[2] - N[2] * d}, S[3], T[3];
        if (fabsf(N[2]) > 0.70710678f) {
            float s0[3] = {1, 0, 0};
            T[0] = s0[1] * N[2] - s0[2] * N[1], T[1] = s0[2] * N[0] - s0[0] * N[2], T[2] = s0[0] * N[1] - s0[1] * N[0];
            S[0] = N[1] * T[2] - N[2] * T[1], S[1] = N[2] * T[0] - N[0] * T[2], S[2] = N[0] * T[1] - N[1] * T[0];
        } else {
            T[0] = 0, T[1] = 0, T[2] = -1;
            S[0] = N[1] * T[2] - N[2] * T[1], S[1] = N[2] * T[0] - N[0] * T[2], S[2] = N[0] * T[1] - N[1] * T[0];
            T[0] = S[1] * N[2] - S[2] * N[1], T[1] = S[2] * N[0] - S[0] * N[2], T[2] = S[0] * N[1] - S[1] * N[0];
        }
        float ls = sqrtf(S[0] * S[0] + S[1] * S[1] + S[2] * S[2]), lt = sqrtf(T[0] * T[0] + T[1] * T[1] + T[2] * T[2]);
        for (int c = 0; c < 3; c++) S[c] /= ls, T[c] /= lt;
        float up[3];
        ue_pos(on, up);
        for (char *c = tex; *c; c++) *c = (char)tolower((unsigned char)*c);
        fprintf(o, "%s {\"material\": ", n ? ",\n" : "");
        json_str(o, tex);
        fprintf(o, ", \"pos\": [%.2f, %.2f, %.2f], \"normal\": [%.4f, %.4f, %.4f], \"s\": [%.4f, %.4f, %.4f], "
                   "\"t\": [%.4f, %.4f, %.4f], \"game_pos\": [%.2f, %.2f, %.2f]}",
                up[0], up[1], up[2], N[0], -N[1], N[2], S[0], -S[1], S[2], T[0], -T[1], T[2], p[0], p[1], p[2]);
        n++;
    }
    fprintf(o, "\n]\n");
    fclose(o);
    free(ents);
    return n;
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: ue_export <map.bsp> <out dir>\n");
        return 2;
    }
    char err[512], path[1024];
    struct bl_bsp_world *w = bl_bsp_world_load(argv[1], err, sizeof err);
    if (!w) {
        fprintf(stderr, "ue_export: %s\n", err);
        return 1;
    }
    mkdir(argv[2], 0755);
    int *used = calloc((size_t)w->ntexdata + 1, sizeof *used);
    float (*origin_of)[3] = calloc((size_t)w->nmodels + 1, sizeof *origin_of);
    long nfaces = 0, ndisp = 0;
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        if (hidden(w, f)) continue;
        const struct bl_bsp_texinfo *ti = &w->texinfo[f->texinfo];
        int mat = ti->texdata;
        used[mat] = 1;
        if (f->disp >= 0 && f->dside > 0) {
            // The displacement's grid; texture coordinates from the point brought back
            // onto the face's plane (displacements move along it, near enough).
            int n = f->dside;
            struct vtx *g = calloc((size_t)(n * n), sizeof *g);
            for (int k = 0; k < n * n; k++) {
                const float *p = w->dverts[f->dfirst + k].pos;
                float d = p[0] * f->normal[0] + p[1] * f->normal[1] + p[2] * f->normal[2] - f->dist, q[3];
                for (int a = 0; a < 3; a++) q[a] = p[a] - f->normal[a] * d;
                memcpy(g[k].p, p, sizeof g[k].p);
                uv_of(w, ti, q, g[k].uv);
            }
            // Normals from the grid's neighbours, turned to the face's side.
            for (int r = 0; r < n; r++)
                for (int c = 0; c < n; c++) {
                    const float *a = g[(r < n - 1 ? r + 1 : r) * n + c].p, *b = g[(r > 0 ? r - 1 : r) * n + c].p;
                    const float *e = g[r * n + (c < n - 1 ? c + 1 : c)].p, *h = g[r * n + (c > 0 ? c - 1 : c)].p;
                    float u[3] = {a[0] - b[0], a[1] - b[1], a[2] - b[2]}, v[3] = {e[0] - h[0], e[1] - h[1], e[2] - h[2]};
                    float *nn = g[r * n + c].n;
                    nn[0] = u[1] * v[2] - u[2] * v[1], nn[1] = u[2] * v[0] - u[0] * v[2], nn[2] = u[0] * v[1] - u[1] * v[0];
                    float l = sqrtf(nn[0] * nn[0] + nn[1] * nn[1] + nn[2] * nn[2]);
                    if (nn[0] * f->normal[0] + nn[1] * f->normal[1] + nn[2] * f->normal[2] < 0) l = -l;
                    for (int k = 0; k < 3; k++) nn[k] = l != 0 ? nn[k] / l : f->normal[k];
                }
            for (int r = 0; r + 1 < n; r++)
                for (int c = 0; c + 1 < n; c++) {
                    struct vtx *a = &g[r * n + c], *b = &g[(r + 1) * n + c], *cc = &g[(r + 1) * n + c + 1], *d = &g[r * n + c + 1];
                    // wound to face the way the face does
                    float e1[3], e2[3], x[3];
                    for (int k = 0; k < 3; k++) e1[k] = b->p[k] - a->p[k], e2[k] = cc->p[k] - a->p[k];
                    x[0] = e1[1] * e2[2] - e1[2] * e2[1], x[1] = e1[2] * e2[0] - e1[0] * e2[2], x[2] = e1[0] * e2[1] - e1[1] * e2[0];
                    if (x[0] * a->n[0] + x[1] * a->n[1] + x[2] * a->n[2] >= 0)
                        add_tri(a, b, cc, mat, 0), add_tri(a, cc, d, mat, 0);
                    else
                        add_tri(a, cc, b, mat, 0), add_tri(a, d, cc, mat, 0);
                }
            free(g);
            ndisp++;
            continue;
        }
        if (f->disp >= 0) continue;  // a displacement whose grid was not read
        // A flat face: a fan round its corners (in the game's order, facing its normal); a brush
        // entity's in its own space.
        struct vtx v[64];
        int m = f->count < 64 ? f->count : 64, model = f->model > 0 && f->model < w->nmodels ? f->model : 0;
        for (int k = 0; k < m; k++) {
            const float *p = w->verts[w->index[f->first + k]];
            for (int a = 0; a < 3; a++) v[k].p[a] = p[a] + (model ? 0 : f->origin[a]), v[k].n[a] = f->normal[a];
            uv_of(w, ti, p, v[k].uv);
        }
        if (model) memcpy(origin_of[model], f->origin, sizeof origin_of[model]);
        for (int k = 1; k + 1 < m; k++) add_tri(&v[0], &v[k], &v[k + 1], mat, model);
        nfaces++;
    }
    // One OBJ a cell, triangles reversed (see the top).
    long ntris = 0;
    for (int i = 0; i < ncells; i++) {
        struct cell *cl = &cells[i];
        if (cl->model)
            snprintf(path, sizeof path, "%s/brush_%d.obj", argv[2], cl->model);
        else
            snprintf(path, sizeof path, "%s/world_%d_%d_%d.obj", argv[2], cl->cx, cl->cy, cl->cz);
        FILE *o = fopen(path, "w");
        if (!o) {
            fprintf(stderr, "ue_export: cannot write %s\n", path);
            return 1;
        }
        if (cl->model)
            fprintf(o, "# %s, brush entity %d, %s, in its own space (tests/ue_export.c)\n", w->name, cl->model,
                    w->model_class[cl->model]);
        else
            fprintf(o, "# %s, cell %d %d %d (tests/ue_export.c)\n", w->name, cl->cx, cl->cy, cl->cz);
        for (int t = 0; t < cl->n; t++)
            for (int k = 0; k < 3; k++) {
                float q[3];
                out_pos(cl->t[t].v[k].p, q);
                fprintf(o, "v %.3f %.3f %.3f\n", q[0], q[1], q[2]);
            }
        for (int t = 0; t < cl->n; t++)
            for (int k = 0; k < 3; k++) fprintf(o, "vt %.5f %.5f\n", cl->t[t].v[k].uv[0], 1 - cl->t[t].v[k].uv[1]);
        for (int t = 0; t < cl->n; t++)
            for (int k = 0; k < 3; k++) {
                const float *nn = cl->t[t].v[k].n;
                fprintf(o, "vn %.4f %.4f %.4f\n", nn[0], nn[1], nn[2]);
            }
        for (int mat = 0; mat < w->ntexdata; mat++) {
            int any = 0;
            for (int t = 0; t < cl->n; t++) {
                if (cl->t[t].mat != mat) continue;
                if (!any) fprintf(o, "usemtl m%d\n", mat), any = 1;
                long b = (long)t * 3 + 1;
                fprintf(o, "f %ld/%ld/%ld %ld/%ld/%ld %ld/%ld/%ld\n", b, b, b, b + 2, b + 2, b + 2, b + 1, b + 1, b + 1);
            }
        }
        fclose(o);
        ntris += cl->n;
    }
    // The brush entities: model number, class, where each stands (Unreal's space).
    snprintf(path, sizeof path, "%s/brushes.json", argv[2]);
    FILE *o = fopen(path, "w");
    fprintf(o, "[\n");
    int nbrush = 0;
    for (int i = 0; i < ncells; i++) {
        if (!cells[i].model) continue;
        float u[3];
        ue_pos(origin_of[cells[i].model], u);
        fprintf(o, "%s {\"model\": %d, \"class\": ", nbrush++ ? ",\n" : "", cells[i].model);
        json_str(o, w->model_class[cells[i].model]);
        fprintf(o, ", \"pos\": [%.2f, %.2f, %.2f]}", u[0], u[1], u[2]);
    }
    fprintf(o, "\n]\n");
    fclose(o);
    snprintf(path, sizeof path, "%s/materials.json", argv[2]);
    o = fopen(path, "w");
    fprintf(o, "[\n");
    int first = 1;
    for (int i = 0; i < w->ntexdata; i++) {
        if (!used[i]) continue;
        const struct bl_bsp_texdata *t = &w->texdata[i];
        fprintf(o, "%s {\"slot\": \"m%d\", \"name\": ", first ? "" : ",\n", i), first = 0;
        json_str(o, t->name);
        fprintf(o, ", \"texture\": ");
        json_str(o, t->texture);
        fprintf(o, ", \"glow\": %d, \"see_through\": %d, \"w\": %d, \"h\": %d}", t->glow, t->see_through, t->width, t->height);
    }
    fprintf(o, "\n]\n");
    fclose(o);
    // The lights, converted the same way (intensities as the map compiler stored them).
    snprintf(path, sizeof path, "%s/lights.json", argv[2]);
    o = fopen(path, "w");
    fprintf(o, "[\n");
    for (int i = 0; i < w->nlights; i++) {
        const struct bl_bsp_worldlight *l = &w->lights[i];
        float p[3], bulb[3], n[3] = {l->normal[0], -l->normal[1], l->normal[2]};
        ue_pos(l->origin, p), ue_pos(l->bulb, bulb);
        fprintf(o,
                "%s {\"type\": %d, \"style\": %d, \"pos\": [%.2f, %.2f, %.2f], \"intensity\": [%.4f, %.4f, %.4f], "
                "\"normal\": [%.4f, %.4f, %.4f], \"stopdot\": %.4f, \"stopdot2\": %.4f, \"exponent\": %.3f, \"radius\": %.2f, "
                "\"att\": [%.6f, %.6f, %.8f], \"fixture\": %d, \"bulb\": [%.2f, %.2f, %.2f], \"game_pos\": [%.3f, %.3f, %.3f]}",
                i ? ",\n" : "", l->type, l->style, p[0], p[1], p[2], l->intensity[0], l->intensity[1], l->intensity[2], n[0],
                n[1], n[2], l->stopdot, l->stopdot2, l->exponent, l->radius, l->att[0], l->att[1], l->att[2], l->fixture, bulb[0], bulb[1], bulb[2], l->origin[0],
                l->origin[1], l->origin[2]);
    }
    fprintf(o, "\n]\n");
    fclose(o);
    int missed, ndecals = write_decals(argv[1], w, argv[2], &missed);
    printf("%s: %ld faces and %ld displacements, %ld triangles in %d cells and %d brush entities, %d lights, %d decals (%d on no face) -> %s\n",
           w->name, nfaces, ndisp, ntris, ncells - nbrush, nbrush, w->nlights, ndecals, missed, argv[2]);
    bl_bsp_world_free(w);
    return 0;
}
