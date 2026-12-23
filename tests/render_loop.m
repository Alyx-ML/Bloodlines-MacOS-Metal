// The game's renderer without the game: frames of clears and fills shown one after another,
// and the rules the Video tab asks it for. Checks that
//   - memory does not grow as frames go by (Metal's passes are let go with each frame);
//   - FSR 4 refuses a picture past 3840 x 2160, and live resolution then does nothing;
//   - an upscaler this build lacks is not listed.
// FSR 4 itself is not part of the test: a stand-in says it can be made.
//   (built by tools/build_tests.sh into build/tests/; needs the recompiled modules)
//   render_loop [frames, default 4000]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>

#include "bl_vm.h"
#include "d3d9_objects.h"
#include "d3d9_state.h"

int bl_upscaler_get(int which);
int bl_upscaler_set(int which, int value);
int bl_upscaler_built(int value);
int bl_upscaler_fits(uint32_t width, uint32_t height);
const char *bl_upscaler_refused(void);
int bl_render_live_mode(uint32_t width, uint32_t height);
enum { METALFX = 0, FSR4 = 1, NONE = 2, MTSR = 3 };  // bl_vgui.c's

void *fsr4mtl_create(id<MTLDevice> device, const char *assets, const char **error)
{
    (void)device, (void)assets, (void)error;
    return (void *)1;
}
const char *fsr4mtl_describe(void *fsr4) { return (void)fsr4, "a stand-in"; }

static int failures;
static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    failures += !ok;
}

static double megabytes(void)
{
    task_vm_info_data_t v;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n);
    return (double)v.phys_footprint / 1048576;
}

int main(int argc, char **argv)
{
    int count = argc > 1 ? atoi(argv[1]) : 4000;
    // Settings go to a folder of the test's own, never the player's.
    char home[] = "/tmp/render_loop.XXXXXX";
    if (!mkdtemp(home)) return 2;
    setenv("HOME", home, 1), setenv("BL_DATA_DIR", home, 1);
    unsetenv("BL_WINDOW"), unsetenv("BL_UPSCALER");
    bl_vm_init();

    static struct d3d_state s;
    static struct obj device = {.type = OBJ_DEVICE};
    static struct obj back = {.type = OBJ_SURFACE, .owner = &device, .format = 21, .usage = 1, .width = 640, .height = 480, .levels = 1};
    d3d_state_defaults(&s);
    s.back_buffer = s.render_target[0] = &back;
    s.viewport[2] = 640, s.viewport[3] = 480;
    d3d_render_resize(640, 480);
    double early = 0;
    for (int f = 1; f <= count; f++) {
        for (unsigned i = 0; i < 10; i++) {
            d3d_render_clear(&s, 0, 0, 1, 0xff000000u + i, 1, 0);
            d3d_render_color_fill(&back, 0, 0xff102030u + i);
        }
        d3d_render_present(&s);
        if (f == count / 4) early = megabytes();
    }
    double late = megabytes();
    printf("     %.2f MB at frame %d, %.2f MB at frame %d\n", early, count / 4, late, count);
    check(late - early < 1, "memory: under 1 MB more over the last three quarters of the frames");

    check(bl_upscaler_built(METALFX) && bl_upscaler_built(NONE) && bl_upscaler_built(FSR4) && !bl_upscaler_built(MTSR),
          "upscalers: those in this build are listed, no others");
    check(!bl_upscaler_set(0, MTSR) && bl_upscaler_refused(), "upscalers: one this build lacks is refused, with a reason");
    check(bl_upscaler_fits(5120, 2880), "resolution: any size without FSR 4");
    check(bl_upscaler_set(0, FSR4) && bl_upscaler_get(0) == FSR4 && !bl_upscaler_refused(), "upscalers: FSR 4 chosen at 640 x 480");
    check(bl_upscaler_fits(3840, 2160) && !bl_upscaler_fits(5120, 2880) && !bl_upscaler_fits(3840, 2400),
          "resolution: FSR 4 takes 3840 x 2160 and nothing larger");
    check(!bl_render_live_mode(5120, 2880), "resolution: a larger one is not taken while playing");
    [NSFileManager.defaultManager removeItemAtPath:@(home) error:nil];
    printf("%d failed\n", failures);
    fflush(stdout);
    _exit(failures != 0);  // the renderer's threads are still there
}
