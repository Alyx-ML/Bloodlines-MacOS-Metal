// Damages copies of a map at random and reads each as the game does (bl_bsp_world_load,
// bl_bsp_world_check): a broken download or mod must be refused or read, never crash. Built
// with the address checker, which stops at the first read outside the file; the seed of the
// copy being read is then in <folder>/map_damage.<seed>.bsp's name, and gives it again.
//   (built by tools/build_tests.sh into build/tests/)
//   map_damage <map.bsp> [first seed] [seconds, default 15]
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "bl_bsp.h"

enum { HEADER = 1036, LUMPS = 64 };

int main(int argc, char **argv)
{
    unsigned seed = argc > 2 ? (unsigned)atoi(argv[2]) : 1;
    int seconds = argc > 3 ? atoi(argv[3]) : 15, first = (int)seed;
    FILE *f = argc > 1 ? fopen(argv[1], "rb") : NULL;
    if (!f) return fprintf(stderr, "usage: map_damage <map.bsp> [first seed] [seconds]\n"), 2;
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    rewind(f);
    uint8_t *whole = malloc((size_t)size), *copy = malloc((size_t)size);
    int ok = size > HEADER && fread(whole, 1, (size_t)size, f) == (size_t)size;
    fclose(f);
    if (!ok) return fprintf(stderr, "cannot read %s\n", argv[1]), 2;

    const char *tmp = getenv("TMPDIR");
    char path[1024], old[1024], err[512], summary[1024];
    snprintf(old, sizeof old, "%s/map_damage.%d.bsp", tmp ? tmp : "/tmp", first);
    int copies = 0, accepted = 0;
    // Seeds a thousand apart, so runs begun at 1, 2, 3... at the same time never meet.
    for (time_t end = time(NULL) + seconds; time(NULL) < end; seed += 1000) {
        srandom(seed);
        memcpy(copy, whole, (size_t)size);
        int mode = (int)(random() % 4), changes = 1 + (int)(random() % 12);
        for (int i = 0; i < changes; i++) {
            long at = mode == 0 ? random() % HEADER : random() * 4 % size;
            if (mode >= 2) {  // inside one of the map's tables
                const uint8_t *l = whole + 8 + 16 * (random() % LUMPS);
                int32_t off, len;
                memcpy(&off, l, 4), memcpy(&len, l + 4, 4);
                if (len < 4 || off < 0 || (long)off + len > size) continue;
                at = off + random() % len;
            }
            const uint32_t values[] = {0, 0xffffffffu, 0x7fffffffu, 0x80000000u, 0x7fc00000u, 0xffff, (uint32_t)random()};
            if (at + 4 <= size) memcpy(copy + at, &values[random() % 7], (size_t)1 << random() % 3);
        }
        long len = random() % 10 ? size : random() % size;  // one in ten cut short
        snprintf(path, sizeof path, "%s/map_damage.%u.bsp", tmp ? tmp : "/tmp", seed);
        rename(old, path);
        strcpy(old, path);
        if (!(f = fopen(path, "wb")) || (fwrite(copy, 1, (size_t)len, f), fclose(f))) return perror(path), 2;
        struct bl_bsp_world *w = bl_bsp_world_load(path, err, sizeof err);
        copies++;
        if (!w) continue;
        accepted++;
        bl_bsp_world_check(w, summary, sizeof summary);
        bl_bsp_world_free(w);
    }
    unlink(old);
    printf("ok   %s: %d damaged copies read, %d of them usable\n", argv[1], copies, accepted);
    return 0;
}
