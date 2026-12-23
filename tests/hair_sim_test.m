// Offline test of runtime/d3d9/hair_sim.inc on a strand hair file (no game; a Metal 3 queue). Build:
//   tools/build_tests.sh
// Run: build/tests/hair_sim_test <name>_hair.bin [0 still | 1 head turning | 2 turning and walking | 3 a sudden turn
//   | 4 idle sway at uneven frame times | 5 nodding while talking, likewise | 6 walking off and stopping]
// (reads build/tinynedo, beside build/tests). Prints how far the guides and drawn strands leave the pose.
#import <Metal/Metal.h>
#include <mach-o/dyld.h>
#include <stdarg.h>
#include <math.h>
static id<MTLDevice> mtl;
static unsigned long frames;
static double fake_now = 1000;
#define CFAbsoluteTimeGetCurrent() (fake_now)
static void bl_fatal(const char *f, ...) { va_list a; va_start(a, f); vfprintf(stderr, f, a); fputc('\n', stderr); exit(1); }
@interface BLCompute : NSObject
@end
@implementation BLCompute { id<MTLComputeCommandEncoder> _e; }
- (instancetype)initWith:(id<MTLComputeCommandEncoder>)e { self = [super init]; _e = e; return self; }
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [_e setBuffer:b offset:o atIndex:i]; }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)p { [_e setComputePipelineState:p]; }
- (void)dispatchThreadgroups:(MTLSize)g threadsPerThreadgroup:(MTLSize)t { [_e dispatchThreadgroups:g threadsPerThreadgroup:t]; }
- (void)endEncoding { [_e endEncoding]; }
@end
static id<MTLCommandBuffer> cb;
static BLCompute *stat_compute(const char *n) { (void)n; return [[BLCompute alloc] initWith:[cb computeCommandEncoder]]; }
static id<MTLBuffer> up; static NSUInteger up_off;
static id<MTLBuffer> upload(const void *d, NSUInteger n, NSUInteger *o) {
    up_off = (up_off + 255) & ~255ul; memcpy((uint8_t *)up.contents + up_off, d, n); *o = up_off; up_off += n; return up; }
static id<MTLComputePipelineState> kernel_of(id<MTLLibrary> lib, NSString *name, id<MTLComputePipelineState> __strong *c) {
    if (*c) return *c; NSError *e = nil; id<MTLFunction> f = [lib newFunctionWithName:name];
    if (!f) bl_fatal("no kernel %s", name.UTF8String);
    *c = [mtl newComputePipelineStateWithFunction:f error:&e]; if (!*c) bl_fatal("%s", e.description.UTF8String); return *c; }
static int invert4d(const double m[4][4], double out[4][4]) {
    double a[4][8];
    for (int i = 0; i < 4; i++) for (int j = 0; j < 8; j++) a[i][j] = j < 4 ? m[i][j] : (j - 4 == i);
    for (int c = 0; c < 4; c++) { int p = c;
        for (int i = c + 1; i < 4; i++) if (fabs(a[i][c]) > fabs(a[p][c])) p = i;
        if (fabs(a[p][c]) < 1e-15) return 0;
        for (int j = 0; j < 8; j++) { double t = a[c][j]; a[c][j] = a[p][j], a[p][j] = t; }
        double d = 1 / a[c][c]; for (int j = 0; j < 8; j++) a[c][j] *= d;
        for (int i = 0; i < 4; i++) { if (i == c) continue; double f = a[i][c]; for (int j = 0; j < 8; j++) a[i][j] -= f * a[c][j]; } }
    for (int i = 0; i < 4; i++) for (int j = 0; j < 4; j++) out[i][j] = a[i][j + 4];
    return 1; }
static struct { float m[4][4]; } taa_cams[1];
static int taa_world_cam(float *p) { (void)p; return 0; }
struct hair_swap { id<MTLBuffer> ib; uint32_t nidx, npts; float *rest, *scalp; uint32_t nscalp; struct hsim *sim; int sim_failed;
                   id<MTLBuffer> sway_buf, sway_st; };
struct hair_cap { struct hair_swap *hs; id<MTLBuffer> cap; float sim_iv[2]; float sim_fwd[4][4], sim_inv[4][4]; };
#define MTLResourceStorageModePrivate MTLResourceStorageModeShared
#include "hair_sim.inc"

int main(int argc, char **argv) {
  @autoreleasepool {
    mtl = MTLCreateSystemDefaultDevice();
    up = [mtl newBufferWithLength:1 << 20 options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [mtl newCommandQueue];
    NSData *d = argc > 1 ? [NSData dataWithContentsOfFile:@(argv[1])] : nil;
    const uint32_t *hd = d.bytes;
    // The format is in tex_detail.m (bl_detail_hair). Only version 3 holds strands: version 1
    // is strips of hair, or an empty file for a part that is not drawn, and neither moves.
    if (d.length < 20 || memcmp(hd, "BLHM", 4) || (hd[1] != 1 && hd[1] != 3)) bl_fatal("not a hair file (version 1 or 3)");
    if (hd[1] == 1) return printf("version 1, %u vertices: no strands, nothing moves\n", hd[2]), 0;
    uint32_t nv = hd[2], ni = hd[3], na = hd[4];
    if (d.length < 20 + (size_t)nv * 48 + (size_t)ni * 4 + (size_t)na * 12 + 20) bl_fatal("the hair file is cut short");
    const uint8_t *p = (const uint8_t *)d.bytes + 20;
    float sc = 52.49f, *rest = malloc(nv * 12);
    for (uint32_t i = 0; i < nv; i++) for (int k = 0; k < 3; k++) rest[i * 3 + k] = ((const float *)(p + i * 48))[k] * sc;
    p += (size_t)nv * 48; const uint32_t *idx = (const uint32_t *)p; p += (size_t)ni * 4; p += na * 12 + 16;
    uint32_t nb; memcpy(&nb, p, 4); p += 4; float *scalp = malloc(nb * 12);
    for (uint32_t i = 0; i < nb * 3; i++) scalp[i] = ((const float *)p)[i] * sc;
    float lo[3] = {1e9, 1e9, 1e9}, hi[3] = {-1e9, -1e9, -1e9};
    for (uint32_t i = 0; i < nv; i++) for (int k = 0; k < 3; k++) lo[k] = fminf(lo[k], rest[i*3+k]), hi[k] = fmaxf(hi[k], rest[i*3+k]);
    printf("points %u segs %u scalp %u; extent %.1f x %.1f x %.1f in\n", nv, ni / 2, nb, hi[0]-lo[0], hi[1]-lo[1], hi[2]-lo[2]);
    struct hair_swap hs = {0}; hs.ib = [mtl newBufferWithBytes:idx length:ni * 4 options:MTLResourceStorageModeShared];
    hs.nidx = ni, hs.npts = nv, hs.rest = rest, hs.scalp = scalp, hs.nscalp = nb;
    // The fringe's sway (hs_sway): its offset in the world (sway_st[4]), size and jitter.
    double sw_peak = 0, sw_sum = 0, sw_j = 0, sw_jmax = 0; long sw_n = 0, sw_jn = 0;
    float swo[3] = {0}, swo2[3] = {0};
    hs.sway_buf = [mtl newBufferWithLength:16 options:MTLResourceStorageModeShared];
    hs.sway_st = [mtl newBufferWithLength:80 options:MTLResourceStorageModeShared];
    memset(hs.sway_buf.contents, 0, 16), memset(hs.sway_st.contents, 0, 80);
    struct hair_cap c = {0}; c.hs = &hs; c.cap = [mtl newBufferWithLength:nv * 32 options:MTLResourceStorageModeShared];
    // Camera: 40 in in front of the head (world: head at H), looking along -y... simple: view = translate, proj = d3d.
    double H[3] = {-1053.9, 628.1, -217.9}, cen[3] = {(lo[0]+hi[0])/2, (lo[1]+hi[1])/2, (lo[2]+hi[2])/2};
    int motion = argc > 2 ? atoi(argv[2]) : 0;
    float *world = malloc(nv * 12), *prevoff = calloc(nv * 3, 4), *prev2 = calloc(nv * 3, 4);
    double peak_free = 0, peak_mean = 0, gpu_ms = 0, wob_sum = 0, wob_max = 0; long wob_n = 0, wob_big = 0, zig = 0; double *pd2 = calloc(nv * 3, sizeof(double));
    int nojit = getenv("HS_NOJIT") != NULL;
    for (int f = 0; f < 240; f++) {
        frames++, fake_now += 1.0 / 55 + (motion >= 4 ? ((f * 37) % 11 - 5) * 0.0006 : 0), up_off = 0;
        double ang = motion == 5 ? 0.06 * sin(f * 0.25) + 0.03 * sin(f * 0.55 + 1) : motion == 4 ? 0.02 * sin(f * 0.05) + 0.006 * sin(f * 0.23) : motion == 3 ? (f < 60 ? 0 : f < 70 ? 1.2 * (f - 60) / 10.0 : 1.2) : motion ? 0.35 * sin(f * 0.15) : 0;  // head turning about z (radians)
        // 6: walks off at 50 in/s (frames 60-150), then stops
        double sh = motion == 2 ? f * 0.05 : motion == 4 ? 0.08 * sin(f * 0.07) : motion == 6 ? (f < 60 ? 0 : f < 150 ? (f - 60) * 50.0 / 55 : 90 * 50.0 / 55) : 0;          // walking along x, 3 in/frame... (0.05*60=3 in/s)
        double ca = cos(ang), sa = sin(ang);
        for (uint32_t i = 0; i < nv; i++) {
            double x = rest[i*3] - cen[0], y = rest[i*3+1] - cen[1], z = rest[i*3+2] - cen[2];
            world[i*3] = H[0] + ca * x - sa * y + sh, world[i*3+1] = H[1] + sa * x + ca * y, world[i*3+2] = H[2] + z;
        }
        // camera at H + (0,-40,0) looking +y, z up. view: x->x, z->y, y->depth.
        double fx = 1.3, fy = 1.3 * 16 / 9.0, A = 1.00028, B = -8.00227;
        double jx = nojit ? 0 : ((f * 7) % 8 - 3.5) / 8, jy = nojit ? 0 : ((f * 5) % 8 - 3.5) / 8;
        double ivx = (1 + 2 * jx) / 1280, ivy = (1 + 2 * jy) / 720;
        double cam[3] = {H[0], H[1] - 40, H[2]};
        double m[4][4] = {{fx, 0, 0, -fx * cam[0]}, {0, 0, fy, -fy * cam[2]}, {0, A, 0, -A * cam[1] + B}, {0, 1, 0, -cam[1]}};
        for (int r = 0; r < 4; r++) for (int k = 0; k < 4; k++) taa_cams[0].m[r][k] = (float)m[r][k];
        c.sim_iv[0] = (float)ivx, c.sim_iv[1] = (float)ivy;
        float *cp = c.cap.contents;
        for (uint32_t i = 0; i < nv; i++) {  // as the shader: float math on m, then the offset
            float P[4] = {world[i*3], world[i*3+1], world[i*3+2], 1}, o[4];
            for (int r = 0; r < 4; r++) o[r] = taa_cams[0].m[r][0]*P[0] + taa_cams[0].m[r][1]*P[1] + taa_cams[0].m[r][2]*P[2] + taa_cams[0].m[r][3];
            o[0] += (float)ivx * o[3], o[1] -= (float)ivy * o[3];
            memcpy(&cp[i * 8], o, 16);
        }
        cb = [q commandBuffer];
        hsim_run(&c);
        [cb commit]; [cb waitUntilCompleted];
        if (cb.error) bl_fatal("gpu: %s", cb.error.description.UTF8String);
        if (f >= 120) gpu_ms += (cb.GPUEndTime - cb.GPUStartTime) * 1000 / 120;
        {   // the sway's offset in the world, its size and frame-to-frame jitter
            const float *o = (const float *)hs.sway_st.contents + 16;
            double l = sqrt(o[0]*o[0] + o[1]*o[1] + o[2]*o[2]);
            sw_peak = fmax(sw_peak, l), sw_sum += l, sw_n++;
            if (f >= 2) {
                double e2 = 0;
                for (int k = 0; k < 3; k++) { double q2 = o[k] - 2 * swo[k] + swo2[k]; e2 += q2 * q2; }
                e2 = sqrt(e2), sw_j += e2, sw_jn++, sw_jmax = fmax(sw_jmax, e2);
            }
            memcpy(swo2, swo, 12), memcpy(swo, o, 12);
        }
        // Back to world: how far each point moved from its pose.
        double dmax = 0, dsum = 0; uint32_t nmoved = 0, imax = 0;
        for (uint32_t i = 0; i < nv; i++) {
            double cc[4] = {cp[i*8], cp[i*8+1], cp[i*8+2], cp[i*8+3]}, w[4];
            for (int r = 0; r < 4; r++) w[r] = c.sim_inv[r][0]*cc[0] + c.sim_inv[r][1]*cc[1] + c.sim_inv[r][2]*cc[2] + c.sim_inv[r][3]*cc[3];
            double dx = w[0]/w[3] - world[i*3], dy = w[1]/w[3] - world[i*3+1], dz = w[2]/w[3] - world[i*3+2], dd = sqrt(dx*dx+dy*dy+dz*dz);
            dsum += dd; if (dd > 0.01) nmoved++; if (dd > dmax) dmax = dd, imax = i;
            // Wobble: how far the point's offset changed since the last frame (the last 120 frames).
            if (f >= 120) {
                // the second difference: smooth swinging has a little, frame-to-frame jitter a lot
                double ex = dx - 2 * prevoff[i*3] + prev2[i*3], ey = dy - 2 * prevoff[i*3+1] + prev2[i*3+1], ez = dz - 2 * prevoff[i*3+2] + prev2[i*3+2], e = sqrt(ex*ex+ey*ey+ez*ez);
                wob_sum += e, wob_n++, wob_max = fmax(wob_max, e), wob_big += e > 0.01;
                // boiling: the push flips direction every frame (a zigzag), not a smooth swing
                double *pd = &pd2[i*3];
                if (f > 120 && ex*pd[0] + ey*pd[1] + ez*pd[2] < -0.3 * e * sqrt(pd[0]*pd[0]+pd[1]*pd[1]+pd[2]*pd[2]) && e > 0.004) zig++;
                pd[0] = ex, pd[1] = ey, pd[2] = ez;
            }
            memcpy(&prev2[i*3], &prevoff[i*3], 12);
            prevoff[i*3] = dx, prevoff[i*3+1] = dy, prevoff[i*3+2] = dz;
        }
        {
            int show = f % 40 == 0 || f == 239 || ((motion == 3 || motion == 6) && f >= 60 && f <= 180 && f % 5 == 0);
            struct hsim *h = hs.sim; const float *pos = h->pos.contents, *tg = h->tgt.contents, *inf = h->info.contents;
            double band[4] = {0}, bmax[4] = {0}; int bn[4] = {0};
            for (uint32_t i = 0; i < h->nodes; i++) {
                double dx = pos[i*4]-tg[i*4], dy = pos[i*4+1]-tg[i*4+1], dz = pos[i*4+2]-tg[i*4+2], dd = sqrt(dx*dx+dy*dy+dz*dz) / 0.0254;
                float w2 = inf[i*4+2] > 0.5f ? -1 : inf[i*4+1] / inf[i*4];
                int b = w2 < 0 ? 0 : w2 > 3000 ? 1 : w2 > 500 ? 2 : 3;
                band[b] += dd, bn[b]++, bmax[b] = fmax(bmax[b], dd);
                if (b == 3) peak_free = fmax(peak_free, dd);
            }
            const uint32_t *sg = h->segs.contents; const float *sm = h->seg_meta.contents; double smax = 0;
            for (uint32_t k = 0; k < h->nsegs; k++) { uint32_t a = sg[k*2], b2 = sg[k*2+1];
                double dx = pos[a*4]-pos[b2*4], dy = pos[a*4+1]-pos[b2*4+1], dz = pos[a*4+2]-pos[b2*4+2];
                if (sm[k*4] > 0.005f) smax = fmax(smax, sqrt(dx*dx+dy*dy+dz*dz) / sm[k*4]); }
            if (show && f == 0) { double mn = 1e9, mx = 0, sum = 0; for (uint32_t k = 0; k < h->nsegs; k++) { double L = sm[k*4] * 100; mn = fmin(mn, L); mx = fmax(mx, L); sum += L; }
                printf("   rest lengths cm: min %.3f mean %.3f max %.3f\n", mn, sum / h->nsegs, mx); }
            if (bn[3]) peak_mean = fmax(peak_mean, band[3] / bn[3]);
            if (show) printf("   nodes off pose: pinned %.3f (max %.3f), near %.3f (max %.2f) n%d, mid %.3f (max %.2f) n%d, free %.3f (max %.2f) n%d; worst stretch x%.2f\n",
                   bn[0] ? band[0]/bn[0] : 0, bmax[0], bn[1] ? band[1]/bn[1] : 0, bmax[1], bn[1], bn[2] ? band[2]/bn[2] : 0, bmax[2], bn[2], bn[3] ? band[3]/bn[3] : 0, bmax[3], bn[3], smax);
        }
        if (f < 5 || f % 20 == 0) printf("frame %3d: moved mean %.3f in, max %.3f in (point %u), %u over 0.01 in\n", f, dsum / nv, dmax, imax, nmoved);
    }
    printf("sway: at most %.3f in, mean %.4f; jitter mean %.5f, max %.4f in a frame\n", sw_peak, sw_sum / sw_n, sw_j / sw_jn, sw_jmax);
    printf("jitter (frames 120-239): mean %.4f in a frame, max %.3f in, %.2f%% of points over 0.01 in; zigzag %.2f%%; GPU %.2f ms a frame; loose ends at most %.2f in off the pose (mean at most %.2f)\n", wob_sum / wob_n, wob_max, 100.0 * wob_big / wob_n, 100.0 * zig / wob_n, gpu_ms, peak_free, peak_mean);
  }
  return 0;
}
