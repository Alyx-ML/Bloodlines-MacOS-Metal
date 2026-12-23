// ue_scene.c's grouping of strips into models (tools/ue_scene_check.py writes the draws): each
// draw read from a file (triangles, vertex positions, its texture's name, the matrices in its
// bone slots) goes
// through ue_scene_strip and ue_scene_note as metal_render.m's draws do; then the frame is
// published and its models printed ("id bones set", then each set bone's 12 floats), for the
// script to check against the poses it gave. The index is the build's (build/ue_scene), found
// from this binary's folder (build/tests).
//     ue_scene_unit <draws file>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "../runtime/bl_engine_lights.h"
#include "../runtime/d3d9/ue_scene.h"

int bl_light_style(int style) { (void)style; return BL_LIGHT_STYLE_NORMAL; }
int bl_dynamic_lights(struct bl_dlight *out, int max) { (void)out, (void)max; return 0; }

int main(int argc, char **argv)
{
    FILE *f = argc > 1 ? fopen(argv[1], "rb") : NULL;
    if (!f) return fprintf(stderr, "usage: ue_scene_unit <draws file>\n"), 2;
    uint32_t hdr[3];  // triangles, vertices, the texture name's length
    int draws = 0, known = 0;
    while (fread(hdr, 4, 3, f) == 3) {
        char tex[256] = {0};
        float *pos = malloc(12 * hdr[1] + 4);
        uint32_t *idx = malloc(12 * hdr[0] + 4);
        static uint32_t vs_f[256][4];  // kept from draw to draw, as the game's constants are
        uint64_t mask;
        if (hdr[2] >= sizeof tex || fread(pos, 12, hdr[1], f) != hdr[1] || fread(idx, 12, hdr[0], f) != hdr[0] ||
            fread(tex, 1, hdr[2], f) != hdr[2] || fread(&mask, 8, 1, f) != 1)
            return fprintf(stderr, "short file\n"), 1;
        for (int sl = 0; sl < 64; sl++)
            if (mask >> sl & 1 && fread(vs_f[48 + 3 * sl], 48, 1, f) != 1) return fprintf(stderr, "short file\n"), 1;
        struct prop_elem el = {0, 0, 2, 0, 0};  // float3 position
        struct prop_in in = {.el = &el, .nel = 1, .idx = idx, .ntris = hdr[0]};
        in.data[0] = (const uint8_t *)pos, in.stride[0] = 12, in.nverts[0] = hdr[1];
        int strip = ue_scene_listed(hdr[0]) ? ue_scene_strip(&in, hdr[2] ? tex : NULL) : -1;
        draws++, known += strip >= 0;
        if (strip >= 0) ue_scene_note(strip, (const uint32_t (*)[4])vs_f);
        free(pos), free(idx);
    }
    fclose(f);
    fprintf(stderr, "%d draws, %d recognised\n", draws, known);
    ue_scene_publish(1);
    int fd = shm_open("/bl_ue_scene", O_RDONLY);
    if (fd < 0) return fprintf(stderr, "no shared memory\n"), 1;
    size_t size = sizeof(struct ue_scene) + UE_SCENE_BYTES;
    const uint8_t *p = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return 1;
    const struct ue_scene *s = (const struct ue_scene *)p;
    const uint8_t *at = p + sizeof *s;
    for (uint32_t k = 0; k < s->models; k++) {
        const struct ue_scene_model *m = (const struct ue_scene_model *)at;
        const float *b = (const float *)(at + sizeof *m);
        printf("model %u %u", m->id, m->bones);
        for (uint32_t i = 0; i < m->bones; i++)
            if (m->set[i / 32] >> (i % 32) & 1) {
                printf(" %u", i);
                for (int j = 0; j < 12; j++) printf(":%.6g", b[12 * i + j]);
            }
        printf("\n");
        at += sizeof *m + 48 * (size_t)m->bones;
    }
    shm_unlink("/bl_ue_scene");
    return 0;
}
