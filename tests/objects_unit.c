// The D3D9 object table (d3d9_objects.c) under several threads: one thread makes and
// frees objects (past several table blocks, so the table grows), while others look up
// objects made before, as the sound threads do while a level's textures are made. Every
// lookup must find its own object, and a freed object's index must be given out again.
// Built and run by tools/runtime_unit.sh with the runtime's own objects; the renderer
// and sound pieces the table calls are stand-ins here.
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

#include "bl_win32.h"
#include "d3d9_objects.h"

// --- stand-ins ---------------------------------------------------------------------

void (*ptr_initialize_pointers)(uint64_t);
void bl_guest_backtrace(uint32_t sp) { (void)sp; }
void c_bl_guest_invoke(void *cpu) { (void)cpu; abort(); }  // no guest code runs here
void d3d_render_forget(struct obj *o) { (void)o; }
void d3d_render_free(struct obj *o) { (void)o; }
void dsound_buffer_free(struct obj *o) { (void)o; }
uint32_t d3d_device_guest(void) { return 0; }
uint32_t d3d_viewport_word(int i) { (void)i; return 0; }
const char *const bl_com_method_names[1];
const uint8_t bl_com_method_nargs[1];

// --- the test ----------------------------------------------------------------------

enum { KEPT = 64, MADE = 20000, READERS = 3 };
static struct obj *kept[KEPT];
static atomic_int done;
static atomic_long lookups, wrong;

static void *reader(void *arg)
{
    (void)arg;
    while (!atomic_load(&done))
        for (int i = 0; i < KEPT; i++) {
            if (obj_of(kept[i]->guest) != kept[i]) atomic_fetch_add(&wrong, 1);
            atomic_fetch_add(&lookups, 1);
        }
    return NULL;
}

// Waits until the readers have looked something up since the last wait: on a busy Mac they
// may not have started, or be paused, and the growth would pass with no lookup in it.
static void let_readers_read(void)
{
    static long seen;
    while (atomic_load(&lookups) <= seen) sched_yield();
    seen = atomic_load(&lookups);
}

int main(void)
{
    bl_vm_init();
    int failures = 0;
    for (int i = 0; i < KEPT; i++) kept[i] = obj_new(OBJ_TEXTURE, 0);
    pthread_t t[READERS];
    for (int i = 0; i < READERS; i++) pthread_create(&t[i], NULL, reader, NULL);
    // Made all at once, so the table grows through several blocks while the readers read;
    // then freed, and made again: the same indices come back.
    static struct obj *made[MADE];
    uint32_t most = 0;
    for (int i = 0; i < MADE; i++) {
        if (i % 1000 == 0) let_readers_read();
        made[i] = obj_new(OBJ_TEXTURE, 0);
        uint32_t ix = *(uint32_t *)bl_g2h(made[i]->guest + 4);
        if (ix > most) most = ix;
    }
    for (int i = 0; i < MADE; i++) obj_release(made[i]);
    uint32_t most_again = 0;
    for (int i = 0; i < MADE; i++) {
        made[i] = obj_new(OBJ_TEXTURE, 0);
        uint32_t ix = *(uint32_t *)bl_g2h(made[i]->guest + 4);
        if (ix > most_again) most_again = ix;
    }
    atomic_store(&done, 1);
    for (int i = 0; i < READERS; i++) pthread_join(t[i], NULL);
    int ok = atomic_load(&wrong) == 0 && atomic_load(&lookups) > 0;
    printf("%s objects: %ld lookups during growth, each found its own object\n", ok ? "ok  " : "FAIL",
           (long)atomic_load(&lookups));
    failures += !ok;
    ok = most_again == most;
    printf("%s objects: freed indices are given out again (highest %u, then %u)\n", ok ? "ok  " : "FAIL", most,
           most_again);
    failures += !ok;
    printf("%d of 2 checks passed\n", 2 - failures);
    return failures != 0;
}
