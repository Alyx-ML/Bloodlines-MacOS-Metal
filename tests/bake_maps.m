// Bakes maps' lighting ahead of time (lm_bake.m), denoised (lm_denoise.m), into build/lightmaps, the bakes that ship
// with the game: the game never bakes, and a map with no bake keeps its own lighting
// (lm_bake.h, bl_bake_shipped). A map whose bake is already there, made from the map as it
// is, with its light less the lamps', is skipped, so a run can stop and go on later.
//   bake_maps [-t seconds] <map.bsp>...
// -t: no map is started past that many seconds (a hub takes about two minutes), so one run
// stays short; run it again for the rest. The bakes are made from the player's own game
// files: never committed.
//   (built by tools/build_tests.sh into build/tests/)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "bl_bsp.h"
#include "lm_bake.h"
#include "lm_denoise.h"

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        double limit = 0, t0 = now();
        int first = 1;
        if (argc > first + 1 && !strcmp(argv[first], "-t")) limit = atof(argv[first + 1]), first += 2;
        if (first >= argc) {
            fprintf(stderr, "usage: %s [-t seconds] <map.bsp>...\n", argv[0]);
            return 2;
        }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        int baked = 0, had = 0, failed = 0, left = 0;
        for (int i = first; i < argc; i++) {
            char err[512], path[1200];
            struct bl_bsp_world *w = bl_bsp_world_load(argv[i], err, sizeof err);
            if (!w) {
                fprintf(stderr, "%s: %s\n", argv[i], err);
                failed++;
                continue;
            }
            struct bl_bake *b = bl_bake_shipped(argv[i], w, path, sizeof path);
            if (b && !b->bounce) bl_bake_free(b), b = NULL;
            if (b) {
                had++;
            } else if (limit > 0 && now() - t0 > limit) {
                left++;
            } else {
                double t = now();
                b = bl_bake_map(dev, w, bl_bake_scale(w), 3, err, sizeof err);
                double td = now();
                if (b && !bl_bake_denoise(b, w, err, sizeof err)) bl_bake_free(b), b = NULL;
                if (b && b->bounce) {  // the light less the lamps', likewise
                    uint32_t(*all)[4] = b->light;
                    b->light = b->bounce;
                    int ok = bl_bake_denoise(b, w, err, sizeof err);
                    b->bounce = b->light, b->light = all;
                    if (!ok) bl_bake_free(b), b = NULL;
                }
                if (b && bl_bake_ship(argv[i], b, w, path, sizeof path)) {
                    printf("%s, denoised in %.1f s (%.0f s) -> %s\n", b->summary, now() - td, now() - t, path);
                    baked++;
                } else {
                    fprintf(stderr, "%s: %s\n", argv[i], b ? "not written" : err);
                    failed++;
                }
            }
            fflush(stdout);
            bl_bake_free(b);
            bl_bsp_world_free(w);
        }
        printf("baked %d, already there %d, failed %d, left for the next run %d (%.0f s)\n", baked, had, failed, left,
               now() - t0);
        return failed ? 1 : 0;
    }
}
