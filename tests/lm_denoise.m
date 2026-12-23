// The bake's denoiser (lm_denoise.h): Open Image Denoise 2's "RTLightmap" filter, on the GPU
// (Metal) where the library has it. The library's C calls are declared here and looked up
// with dlopen, so nothing needs its headers or links against it.
//   BL_DENOISE_DUMP=<dir>   also writes each map's flat light as <dir>/<map>_noisy.png and
//                           _denoised.png (game-derived pictures: keep them in build/)
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lm_denoise.h"

typedef void *oidn_t;
enum { OIDN_FORMAT_FLOAT3 = 3 };
static struct {
    oidn_t (*new_device)(int type);
    void (*commit_device)(oidn_t);
    int (*device_error)(oidn_t, const char **msg);
    oidn_t (*new_buffer)(oidn_t, size_t bytes);
    void (*write_buffer)(oidn_t, size_t offset, size_t bytes, const void *src);
    void (*read_buffer)(oidn_t, size_t offset, size_t bytes, void *dst);
    void (*release_buffer)(oidn_t);
    oidn_t (*new_filter)(oidn_t, const char *type);
    void (*set_image)(oidn_t, const char *name, oidn_t buf, int format, size_t w, size_t h, size_t offset, size_t pixel,
                      size_t row);
    void (*commit_filter)(oidn_t);
    void (*execute_filter)(oidn_t);
    void (*release_filter)(oidn_t);
} oidn;
static oidn_t device;

static int open_oidn(char *err, int errlen)
{
    if (device) return 1;
    char lib[1200], exe[1024];
    uint32_t n = sizeof exe;
    if (getenv("BL_OIDN_LIB")) snprintf(lib, sizeof lib, "%s", getenv("BL_OIDN_LIB"));
    else if (!_NSGetExecutablePath(exe, &n) && strrchr(exe, '/'))  // build/tests/<tool>
        *strrchr(exe, '/') = 0, snprintf(lib, sizeof lib, "%s/../oidn/oidn-2.5.0.arm64.macos/lib/libOpenImageDenoise.dylib", exe);
    else lib[0] = 0;
    void *h = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        snprintf(err, (size_t)errlen, "denoiser: %s", dlerror());
        return 0;
    }
    struct { void **fn; const char *name; } fns[] = {
        {(void **)&oidn.new_device, "oidnNewDevice"},         {(void **)&oidn.commit_device, "oidnCommitDevice"},
        {(void **)&oidn.device_error, "oidnGetDeviceError"},  {(void **)&oidn.new_buffer, "oidnNewBuffer"},
        {(void **)&oidn.write_buffer, "oidnWriteBuffer"},     {(void **)&oidn.read_buffer, "oidnReadBuffer"},
        {(void **)&oidn.release_buffer, "oidnReleaseBuffer"}, {(void **)&oidn.new_filter, "oidnNewFilter"},
        {(void **)&oidn.set_image, "oidnSetFilterImage"},     {(void **)&oidn.commit_filter, "oidnCommitFilter"},
        {(void **)&oidn.execute_filter, "oidnExecuteFilter"}, {(void **)&oidn.release_filter, "oidnReleaseFilter"},
    };
    for (size_t i = 0; i < sizeof fns / sizeof *fns; i++)
        if (!(*fns[i].fn = dlsym(h, fns[i].name))) {
            snprintf(err, (size_t)errlen, "denoiser: %s has no %s", lib, fns[i].name);
            return 0;
        }
    device = oidn.new_device(0);  // the default: the GPU where the library supports it
    const char *msg = NULL;
    if (device) oidn.commit_device(device);
    if (!device || oidn.device_error(device, &msg)) {
        snprintf(err, (size_t)errlen, "denoiser: no device (%s)", msg ? msg : "?");
        device = NULL;
        return 0;
    }
    return 1;
}

enum { PAD = 3, ATLAS_W = 4096 };  // each face's border of its own edge luxels; the atlas's width

// The flat light (set 0) as a picture, light to sRGB, clipped; for looking at, not exact.
static void dump(const char *dir, const char *name, const float (*px)[3], int w, int h)
{
    uint8_t *rgb = malloc((size_t)w * h * 4);
    for (int i = 0; i < w * h; i++) {
        for (int c = 0; c < 3; c++) {
            float v = px[i][c] / (1.0f + px[i][c]);
            rgb[i * 4 + c] = (uint8_t)(powf(v > 0 ? v : 0, 1.0f / 2.2f) * 255.0f + 0.5f);
        }
        rgb[i * 4 + 3] = 255;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(rgb, (size_t)w, (size_t)h, 8, (size_t)w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(cg);
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/%s.png", dir, name]];
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    if (d) CGImageDestinationAddImage(d, img, NULL), CGImageDestinationFinalize(d), CFRelease(d);
    CGImageRelease(img), CGContextRelease(cg), CGColorSpaceRelease(cs);
    free(rgb);
}

int bl_bake_denoise(struct bl_bake *b, const struct bl_bsp_world *w, char *err, int errlen)
{
    if (!open_oidn(err, errlen)) return 0;
    // The faces, tallest first, along shelves ATLAS_W wide.
    int nf = w->nfaces;
    int *order = malloc(sizeof(int) * (size_t)(nf + 1)), n = 0;
    for (int i = 0; i < nf; i++)
        if (b->faces[i].offset >= 0) order[n++] = i;
    const struct bl_bake_face *fs = b->faces;
    qsort_b(order, (size_t)n, sizeof *order, ^(const void *a, const void *c) {
        return fs[*(const int *)c].h - fs[*(const int *)a].h;
    });
    int *ax = malloc(sizeof(int) * (size_t)(nf + 1)), *ay = malloc(sizeof(int) * (size_t)(nf + 1));
    int x = 0, y = 0, shelf = 0;
    for (int k = 0; k < n; k++) {
        const struct bl_bake_face *f = &fs[order[k]];
        int cw = f->w + 2 * PAD, ch = f->h + 2 * PAD;
        if (x + cw > ATLAS_W) x = 0, y += shelf, shelf = 0;
        ax[order[k]] = x + PAD, ay[order[k]] = y + PAD;
        x += cw, shelf = ch > shelf ? ch : shelf;
    }
    int aw = ATLAS_W, ah = y + shelf;
    size_t bytes = sizeof(float[3]) * (size_t)aw * ah;
    float (*px)[3] = malloc(bytes);
    oidn_t in = oidn.new_buffer(device, bytes), out = oidn.new_buffer(device, bytes);
    oidn_t filter = oidn.new_filter(device, "RTLightmap");
    oidn.set_image(filter, "color", in, OIDN_FORMAT_FLOAT3, (size_t)aw, (size_t)ah, 0, 0, 0);
    oidn.set_image(filter, "output", out, OIDN_FORMAT_FLOAT3, (size_t)aw, (size_t)ah, 0, 0, 0);
    oidn.commit_filter(filter);
    const char *msg = NULL, *dir = getenv("BL_DENOISE_DUMP");
    int ok = !oidn.device_error(device, &msg);
    for (int set = 0; set < 4 && ok; set++) {
        memset(px, 0, bytes);
        for (int k = 0; k < n; k++) {
            const struct bl_bake_face *f = &fs[order[k]];
            int x0 = ax[order[k]], y0 = ay[order[k]];
            for (int j = -PAD; j < f->h + PAD; j++)
                for (int i = -PAD; i < f->w + PAD; i++) {
                    int si = i < 0 ? 0 : i >= f->w ? f->w - 1 : i, sj = j < 0 ? 0 : j >= f->h ? f->h - 1 : j;
                    bl_bake_unpack(b->light[f->offset + sj * f->w + si][set], px[(size_t)(y0 + j) * aw + x0 + i]);
                }
        }
        char name[600];
        snprintf(name, sizeof name, "%s_noisy", w->name);
        if (dir && !set) dump(dir, name, (const float (*)[3])px, aw, ah);
        oidn.write_buffer(in, 0, bytes, px);
        oidn.execute_filter(filter);
        oidn.read_buffer(out, 0, bytes, px);
        if ((ok = !oidn.device_error(device, &msg))) {
            for (int k = 0; k < n; k++) {
                const struct bl_bake_face *f = &fs[order[k]];
                for (int j = 0; j < f->h; j++)
                    for (int i = 0; i < f->w; i++) {
                        float *v = px[(size_t)(ay[order[k]] + j) * aw + ax[order[k]] + i];
                        for (int c = 0; c < 3; c++) v[c] = v[c] > 0 ? v[c] : 0;
                        b->light[f->offset + j * f->w + i][set] = bl_bake_pack(v);
                    }
            }
            snprintf(name, sizeof name, "%s_denoised", w->name);
            if (dir && !set) dump(dir, name, (const float (*)[3])px, aw, ah);
        }
    }
    if (!ok) snprintf(err, (size_t)errlen, "denoiser: %s", msg ? msg : "failed");
    oidn.release_filter(filter), oidn.release_buffer(in), oidn.release_buffer(out);
    free(px), free(order), free(ax), free(ay);
    return ok;
}
