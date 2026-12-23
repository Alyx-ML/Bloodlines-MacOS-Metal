// --- planar reflections test (BL_PLANAR) ---------------------------------------------------
// A test, switched on by BL_PLANAR alone (no menu option), kept apart so it can be removed
// whole: included by metal_render.m, which calls in at the lines marked "planar test".
//
// The floor under the camera reflects the world as a mirror would. Each of the world view's
// draws is noted as it is drawn (planar_note: its device state, with a reference on what
// it points at, and the vertex and index buffers it was drawn with) and drawn again at the
// world view's end (planar_run, from post_run) into a picture of its own, with its
// view-projection rows (c4..c7 and c8..c11, or the fixed-function c0..c3) turned through
// X = V R V^-1: the camera's view-projection V with the world mirrored in the floor's plane
// (R) between, and the near plane tilted onto the floor (oblique near plane, Lengyel 2005)
// so nothing under it shows. The mirror flips the triangles' winding. The reflections
// (post_ssr) then take that picture where the pixel lies on the floor's plane and the
// picture has something there (planar_apply), sharp on smooth floors and blurred from its
// levels on rough ones; elsewhere they are as they were. The reflections' strength, their
// Fresnel and the wet ground's are unchanged: only what is reflected changes.
//
// The floor's height: each frame a grid of the picture's lower part is looked at for flat
// ground (planar_apply's samples, read back a few frames later), and the height most of the
// reflective ground there shares below the camera is taken (most of any flat ground when
// little of it reflects).

static int planar_wanted(void)
{
    static int on = -1;
    if (on < 0) on = getenv("BL_PLANAR") && strcmp(getenv("BL_PLANAR"), "0");
    return on;
}

@interface BLPlanarDraw : NSObject {
@public
    struct d3d_state s;
    uint32_t type, count;
    int indexed, hair_pass, has_hair, remodelled, brush_remodelled;
    int flags;  // the pass's attachments: info, albedo, surface, disp (bits 0..3)
    id<MTLBuffer> vb[16];
    NSUInteger vo[16];
    uint32_t streams;  // bit n: stream n bound
    id<MTLBuffer> ib;
    NSUInteger io;
    MTLIndexType it;
    uint32_t ic;
    NSInteger bv;
    MTLPrimitiveType prim;
    NSUInteger vstart, vcount;
    struct lightmap_page *lm;
    uint32_t lm_stages;
    struct prop_swap *prop;
    struct hair_swap hair;
}
@end
@implementation BLPlanarDraw
- (void)dealloc
{
    state_refs(&s, obj_release);
}
@end

static NSMutableArray<BLPlanarDraw *> *planar_held;
static int dump_this_frame(unsigned long n);
// With BL_DUMP_FRAME: the mirror's picture (planar_N.png) and the reflections with it (planar_refl_N.png).
static void planar_dump(id<MTLTexture> t, const char *name)
{
    if (!dump_this_frame(frames)) return;
    char path[1024];
    snprintf(path, sizeof path, "%s/%s_%lu.png", env_dump_dir ? env_dump_dir : ".", name, frames);
    write_png(read_target(t), t.width, t.height, path);
}
static double planar_x[4][4];  // X in the game's clip space (without its widescreen scale)
static float planar_h;         // the floor's height (world z)
static int planar_have_h, planar_live;
static id<MTLTexture> planar_color, planar_depth, planar_side[4], planar_out;

// Notes a draw of the world view as drawn (render_draw), with its vertex bindings.
static void planar_note(struct d3d_state *s, uint32_t type, uint32_t count, id<MTLBuffer> const *vb,
                        const NSUInteger *vo, int indexed, id<MTLBuffer> ib, NSUInteger io, MTLIndexType it,
                        uint32_t ic, NSInteger bv, MTLPrimitiveType prim, NSUInteger vstart, NSUInteger vcount)
{
    if (!planar_wanted() || !planar_draw_ok || planar_now || rain_now || view_state != 1 || menu_frame) return;
    if (hair_swap && hair_swap->strand) return;
    BLPlanarDraw *d = [BLPlanarDraw new];
    d->s = *s;
    state_refs(&d->s, obj_addref);
    d->type = type, d->count = count, d->indexed = indexed, d->hair_pass = hair_pass;
    d->flags = enc_info | enc_albedo << 1 | enc_surface << 2 | enc_disp << 3;
    for (int b = 0; b < 16; b++)
        if (vb[b]) d->vb[b] = vb[b], d->vo[b] = vo[b], d->streams |= 1u << b;
    d->ib = ib, d->io = io, d->it = it, d->ic = ic, d->bv = bv;
    d->prim = prim, d->vstart = vstart, d->vcount = vcount;
    d->lm = lightmap_draw, d->lm_stages = lightmap_stages, d->prop = prop_swap;
    d->remodelled = draw_remodelled, d->brush_remodelled = draw_brush_remodelled;
    if (hair_swap) d->hair = *hair_swap, d->has_hair = 1;
    if (!planar_held) planar_held = [NSMutableArray new];
    [planar_held addObject:d];
}

// A frame's notes, dropped (present: also when no world view ended).
static void planar_drop(void) { planar_held = nil; }

// setup_draw, drawing again for the mirror: the constants with the view-projection rows
// turned through planar_x (taking the game's widescreen scale off and on around it).
static void planar_consts(BLRender *e, BLShader *vs, const float vc[256][4], float clip_y)
{
    float mc[256][4];
    memcpy(mc, vc, sizeof mc);
    double x[4][4];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++)
            x[i][j] = planar_x[i][j] * (i == 1 ? 1.0 / clip_y : 1.0) * (j == 1 ? clip_y : 1.0);
    int from = vs->ff_vertex ? 0 : 4, to = vs->ff_vertex ? 4 : 12;
    for (int r = from; r < to; r += 4)
        for (int i = 0; i < 4; i++)
            for (int k = 0; k < 4; k++) {
                double v = 0;
                for (int j = 0; j < 4; j++) v += x[i][j] * vc[r + j][k];
                mc[r + i][k] = (float)v;
            }
    [e setVertexBytes:mc length:consts_used(vs, 256) * sizeof mc[0] atIndex:20];
}

static id<MTLTexture> planar_texture(MTLPixelFormat pf, NSUInteger w, NSUInteger h, int mips, MTLTextureUsage usage,
                                     id<MTLTexture> __strong *t)
{
    if (!*t || (*t).width != w || (*t).height != h || (*t).pixelFormat != pf) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h
                                                                                 mipmapped:mips ? YES : NO];
        td.usage = usage;
        td.storageMode = MTLStorageModePrivate;
        *t = [mtl newTextureWithDescriptor:td];
        (*t).label = @"planar test";
    }
    return *t;
}

// The floor's height from a frame's samples (world z of flat ground, or -1e30; then whether
// it reflects): the height most of those below the camera share (within 2 units), of the
// reflective ones when there are enough; kept while it still holds most.
#define PLANAR_SAMPLES (32 * 16)
static id<MTLBuffer> planar_samples[4];
static void planar_height(const float cam[3])
{
    id<MTLBuffer> b = planar_samples[frames % 4];
    if (!b) return;
    const float *v = b.contents;
    float z[PLANAR_SAMPLES];
    int n = 0, need = 12;
    for (int i = 0; i < PLANAR_SAMPLES; i++)
        if (v[i] > -1e29f && v[i] < cam[2] - 8 && v[PLANAR_SAMPLES + i] > 0.5f) z[n++] = v[i];
    if (n < need) {
        n = 0, need = 32;
        for (int i = 0; i < PLANAR_SAMPLES; i++)
            if (v[i] > -1e29f && v[i] < cam[2] - 8) z[n++] = v[i];
    }
    if (n < need) return;
    int best = 0, at = 0;
    for (int i = 0; i < n; i++) {
        int c = 0;
        for (int j = 0; j < n; j++) c += fabsf(z[j] - z[i]) <= 2;
        if (c > best) best = c, at = i;
    }
    if (best < need) return;
    if (planar_have_h) {
        int c = 0;
        for (int j = 0; j < n; j++) c += fabsf(z[j] - planar_h) <= 2;
        if (c * 10 >= best * 6) return;
    }
    double sum = 0;
    int c = 0;
    for (int j = 0; j < n; j++)
        if (fabsf(z[j] - z[at]) <= 2) sum += z[j], c++;
    planar_h = (float)(sum / c), planar_have_h = 1;
    fprintf(stderr, "[planar] floor found at height %.1f (%d of %d flat samples), the camera at %.1f\n", planar_h, best, n, cam[2]);
}

// The camera (the world view's, from the TAA's notes) and planar_x for this frame; 0 when
// there is none, or it is not above the floor.
static double planar_vp[4][4], planar_inv[4][4];  // the camera's view-projection (with its widescreen scale) and inverse
static float planar_cam[3];
static int planar_camera(void)
{
    float pos[3];
    int best = taa_world_cam(pos);
    if (best < 0) return 0;
    int pick = best;
    for (int i = 0; i < taa_ncams; i++) {
        float c[3];
        rows_camera(taa_cams[i].m[0], taa_cams[i].m[1], taa_cams[i].m[3], c);
        float dx = c[0] - pos[0], dy = c[1] - pos[1], dz = c[2] - pos[2];
        if (dx * dx + dy * dy + dz * dz < 64.0f * 64.0f && taa_cams[i].n > taa_cams[pick].n) pick = i;
    }
    memcpy(planar_cam, pos, sizeof pos);
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) planar_vp[i][k] = taa_cams[pick].m[i][k];
    if (!invert4d(planar_vp, planar_inv)) return 0;
    planar_height(pos);
    if (!planar_have_h || pos[2] < planar_h + 4) return 0;
    // In the final clip space: F = V R (the world mirrored in z = h), the plane kept above
    // h + 1 (so the floor itself is left out), as a clip-space plane Cc = F^-T C.
    double h = planar_h, R[4][4] = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, -1, 2 * h}, {0, 0, 0, 1}}, F[4][4], Fi[4][4], A[4][4];
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) {
            F[i][k] = 0;
            for (int j = 0; j < 4; j++) F[i][k] += planar_vp[i][j] * R[j][k];
        }
    if (!invert4d(F, Fi)) return 0;
    double C[4] = {0, 0, 1, -(h + 1)}, Cc[4];
    for (int k = 0; k < 4; k++) {
        Cc[k] = 0;
        for (int j = 0; j < 4; j++) Cc[k] += Fi[j][k] * C[j];
    }
    double q[4] = {Cc[0] > 0 ? 1 : Cc[0] < 0 ? -1 : 0, Cc[1] > 0 ? 1 : Cc[1] < 0 ? -1 : 0, 1, 1};
    double dq = Cc[0] * q[0] + Cc[1] * q[1] + Cc[2] * q[2] + Cc[3] * q[3];
    if (!(dq > 1e-12)) return 0;
    // A = V R V^-1, then its z row replaced by Cc / dq taken through A (X = O A).
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) {
            A[i][k] = 0;
            for (int j = 0; j < 4; j++) A[i][k] += F[i][j] * planar_inv[j][k];
        }
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) planar_x[i][k] = A[i][k];
    if (getenv("BL_PLANAR_SAME"))  // TEMP
        for (int i = 0; i < 4; i++)
            for (int k = 0; k < 4; k++) A[i][k] = planar_x[i][k] = i == k;
    if (!getenv("BL_PLANAR_FLAT"))  // TEMP
    for (int k = 0; k < 4; k++) {
        double v = 0;
        for (int j = 0; j < 4; j++) v += Cc[j] / dq * A[j][k];
        planar_x[2][k] = v;
    }
    if (getenv("BL_PLANAR_PROBE") && frames % 300 == 0) {  // TEMP
        double fw[3] = {planar_vp[3][0], planar_vp[3][1], planar_vp[3][2]}, rt[3] = {planar_vp[0][0], planar_vp[0][1], planar_vp[0][2]};
        double lf = sqrt(fw[0]*fw[0]+fw[1]*fw[1]+fw[2]*fw[2]), lr = sqrt(rt[0]*rt[0]+rt[1]*rt[1]+rt[2]*rt[2]);
        for (int k = 0; k < 3; k++) fw[k] /= lf, rt[k] /= lr;
        for (int side = -1; side <= 1; side++)
            for (int dist = 40; dist <= 400; dist *= 3) {
                double p4[4] = {pos[0] + dist * fw[0] + 40 * side * rt[0], pos[1] + dist * fw[1] + 40 * side * rt[1], h + 20, 1}, c[4], m[4];
                for (int i = 0; i < 4; i++) { c[i] = 0; for (int j = 0; j < 4; j++) c[i] += planar_vp[i][j] * p4[j]; }
                for (int i = 0; i < 4; i++) { m[i] = 0; for (int j = 0; j < 4; j++) m[i] += planar_x[i][j] * c[j]; }
                fprintf(stderr, "[planar] probe side %d dist %d: ndc %.2f %.2f z %.4f w %.1f; mirrored ndc %.2f %.2f z %.4f w %.1f\n", side, dist,
                        c[0]/c[3], c[1]/c[3], c[2]/c[3], c[3], m[0]/m[3], m[1]/m[3], m[2]/m[3], m[3]);
            }
        fprintf(stderr, "[planar] fw %.2f %.2f %.2f rt %.2f %.2f %.2f cam %.1f %.1f %.1f\n", fw[0], fw[1], fw[2], rt[0], rt[1], rt[2], pos[0], pos[1], pos[2]);
    }
    return 1;
}

// From post_run, the world view drawn: its draws again, mirrored, into planar_color.
static void planar_run(struct obj *bb, id<MTLTexture> color)
{
    NSArray<BLPlanarDraw *> *held = planar_held;
    planar_held = nil, planar_live = 0;
    if (!planar_wanted() || !held.count) return;
    if (!planar_camera()) return;
    NSUInteger w = color.width, h = color.height;
    MTLTextureUsage rt = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    planar_texture(color.pixelFormat, w, h, 1, rt, &planar_color);
    planar_texture(MTLPixelFormatDepth32Float_Stencil8, w, h, 0, rt, &planar_depth);
    MTL4RenderPassDescriptor *d = [MTL4RenderPassDescriptor new];
    d.colorAttachments[0].texture = planar_color;
    d.colorAttachments[0].loadAction = MTLLoadActionClear;
    d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    d.colorAttachments[0].storeAction = MTLStoreActionStore;
    int flags = held.lastObject->flags;  // the world view's last pass's
    MTLPixelFormat side[4] = {INFO_FORMAT, ALBEDO_FORMAT, SURFACE_FORMAT, DISP_FORMAT};
    for (int i = 0; i < 4; i++)
        if (flags & 1 << i) {
            MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[1 + i];
            a.texture = planar_texture(side[i], w, h, 0, rt, &planar_side[i]);
            a.loadAction = MTLLoadActionClear;
            a.clearColor = MTLClearColorMake(0, 0, 0, 0);
            a.storeAction = MTLStoreActionDontCare;
        }
    d.depthAttachment.texture = d.stencilAttachment.texture = planar_depth;
    d.depthAttachment.loadAction = d.stencilAttachment.loadAction = MTLLoadActionClear;
    d.depthAttachment.clearDepth = 1, d.stencilAttachment.clearStencil = 0;
    d.depthAttachment.storeAction = MTLStoreActionStore;
    d.stencilAttachment.storeAction = MTLStoreActionDontCare;
    BLRender *e = stat_render(d, "planar");
    // The world view's pass as it was while they were drawn.
    struct obj *was_color = enc_color;
    int was[5] = {enc_info, enc_albedo, enc_surface, enc_disp, view_state};
    enc_color = bb, enc_info = flags & 1, enc_albedo = flags >> 1 & 1, enc_surface = flags >> 2 & 1;
    enc_disp = flags >> 3 & 1, view_state = 1, planar_now = 1;
    unsigned long drawn = 0;
    for (BLPlanarDraw *r in held) {
        if (r->flags != flags) continue;
        lightmap_draw = r->lm, lightmap_stages = r->lm_stages, prop_swap = r->prop;
        draw_remodelled = r->remodelled, draw_brush_remodelled = r->brush_remodelled;
        hair_swap = r->has_hair ? &r->hair : NULL, hair_pass = r->hair_pass, draw_prims = r->count;
        struct element el[64];
        int nel = vertex_elements(&r->s, el, 64);
        struct pipe_key k;
        if (!setup_draw(&r->s, e, r->type, el, nel, &k)) continue;
        if (getenv("BL_PLANAR_SAME")) [e setFrontFacingWinding:MTLWindingClockwise];  // TEMP
        for (int b = 0; b < 16; b++)
            if (r->streams & 1u << b) [e setVertexBuffer:r->vb[b] offset:r->vo[b] atIndex:(NSUInteger)b];
        if (r->ib)
            [e drawIndexedPrimitives:r->prim indexCount:r->ic indexType:r->it indexBuffer:r->ib indexBufferOffset:r->io
                       instanceCount:1 baseVertex:r->bv baseInstance:0];
        else
            [e drawPrimitives:r->prim vertexStart:r->vstart vertexCount:r->vcount];
        drawn++;
    }
    lightmap_draw = NULL, prop_swap = NULL, hair_swap = NULL, hair_pass = 0;
    draw_remodelled = draw_brush_remodelled = 0;
    planar_now = 0, enc_color = was_color, enc_info = was[0], enc_albedo = was[1], enc_surface = was[2];
    enc_disp = was[3], view_state = was[4];
    [e endEncoding];
    BLCompute *mips = stat_compute("planar_levels");
    [mips generateMipmapsForTexture:planar_color];
    [mips endEncoding];
    planar_live = 1;
    planar_dump(planar_color, "planar");
    LOG_ONCE("[planar] test on: %lu of %lu draws mirrored in the floor at height %.1f, %lux%lu\n", drawn,
             (unsigned long)held.count, planar_h, (unsigned long)w, (unsigned long)h);
}

static NSString *const planar_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct PP { float4 inv[4]; float2 full, hsize; float h, tol, live, pad; };\n"
     "static float3 world_at(constant PP &a, float2 uv, float d) {\n"
     "    float4 c = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, d, 1.0);\n"
     "    float4 w = float4(dot(a.inv[0], c), dot(a.inv[1], c), dot(a.inv[2], c), dot(a.inv[3], c));\n"
     "    return w.xyz / w.w;\n"
     "}\n"
     // The reflections, taking the mirror's picture where the pixel lies on the floor and
     // the mirror drew something; blurred from its levels by the roughness squared.
     "kernel void planar_apply(texture2d<float> ssr [[texture(0)]], texture2d<float> aux [[texture(1)]],\n"
     "                         depth2d<float> dt [[texture(2)]], texture2d<float> mc [[texture(3)]],\n"
     "                         depth2d<float> md [[texture(4)]], texture2d<float, access::write> out [[texture(5)]],\n"
     "                         constant PP &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
     "    if (p.x >= uint(a.hsize.x) || p.y >= uint(a.hsize.y)) return;\n"
     "    float4 r = ssr.read(p);\n"
     "    out.write(r, p);\n"
     "    if ((r.w < 0.0 && a.live < 1.5) || a.live <= 0.0) return;\n"
     "    float2 uv = (float2(p) + 0.5) / a.hsize;\n"
     "    uint2 f = min(uint2(uv * a.full), uint2(a.full) - 1);\n"
     "    float d = dt.read(f);\n"
     "    if (d >= 1.0) return;\n"
     "    float3 w = world_at(a, uv, d);\n"
     "    if (abs(w.z - a.h) > a.tol || md.read(f) >= 1.0) return;\n"
     "    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);\n"
     "    float rough = max(aux.read(p).w, 0.0);\n"
     "    out.write(float4(mc.sample(s, uv, level(clamp(rough * rough * 12.0, 0.0, 5.0))).rgb, 1.0), p);\n"
     "}\n"
     // Flat ground on a grid over the picture's lower part, for the floor's height: the
     // world z where the point and two beside it share one height, else -1e30; and after
     // them, 1 where it reflects (the reflection info's share).
     "kernel void planar_find(depth2d<float> dt [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                        device float *o [[buffer(1)]],\n"
     "                        constant PP &a [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= 32 || g.y >= 16) return;\n"
     "    float2 uv = float2(0.05 + 0.9 * (float(g.x) + 0.5) / 32.0, 0.35 + 0.63 * (float(g.y) + 0.5) / 16.0);\n"
     "    uint2 f = min(uint2(uv * a.full), uint2(a.full) - 5);\n"
     "    float d0 = dt.read(f), d1 = dt.read(f + uint2(4, 0)), d2 = dt.read(f + uint2(0, 4));\n"
     "    float z = -1e30;\n"
     "    if (d0 < 1.0 && d1 < 1.0 && d2 < 1.0) {\n"
     "        float z0 = world_at(a, (float2(f) + 0.5) / a.full, d0).z;\n"
     "        float z1 = world_at(a, (float2(f + uint2(4, 0)) + 0.5) / a.full, d1).z;\n"
     "        float z2 = world_at(a, (float2(f + uint2(0, 4)) + 0.5) / a.full, d2).z;\n"
     "        if (abs(z1 - z0) < 0.75 && abs(z2 - z0) < 0.75) z = z0;\n"
     "    }\n"
     "    o[g.y * 32 + g.x] = z;\n"
     "    o[512 + g.y * 32 + g.x] = info.read(f).w > 0.004 ? 1.0 : 0.0;\n"
     "}\n";

static id<MTLComputePipelineState> planar_kernel(int which)
{
    static id<MTLLibrary> lib;
    static id<MTLComputePipelineState> k[2];
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:planar_source options:nil error:&error];
        if (!lib) bl_fatal("planar test shader: %s", error.localizedDescription.UTF8String);
    }
    return kernel_of(lib, which ? @"planar_find" : @"planar_apply", &k[which]);
}

// From post_run, after the reflections' filter: post_ssr with the mirror on the floor, and
// the next look for the floor. Returns the texture to use in post_ssr's place.
static id<MTLTexture> planar_apply(id<MTLTexture> ssr, id<MTLTexture> aux, id<MTLTexture> depth, id<MTLTexture> info)
{
    if (!planar_wanted()) return ssr;
    struct {
        float inv[4][4];
        float full[2], hsize[2];
        float h, tol, live, pad;
    } a;
    float pos[3];
    if (taa_world_cam(pos) < 0) return ssr;
    if (!planar_live) {  // still the camera for the look for the floor
        double m[4][4];
        int best = taa_world_cam(NULL);
        for (int i = 0; i < 4; i++)
            for (int k = 0; k < 4; k++) m[i][k] = taa_cams[best].m[i][k];
        if (!invert4d(m, planar_inv)) return ssr;
    }
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) a.inv[i][k] = (float)planar_inv[i][k];
    a.full[0] = (float)depth.width, a.full[1] = (float)depth.height;
    a.hsize[0] = (float)ssr.width, a.hsize[1] = (float)ssr.height;
    // BL_PLANAR=show (for checking the mirror's place): on all the floor, reflective or not.
    a.h = planar_h, a.tol = 3, a.live = planar_live * (strcmp(getenv("BL_PLANAR"), "show") ? 1 : 2), a.pad = 0;
    BLCompute *c = stat_compute("planar_apply");
    if (planar_live) {
        planar_texture(ssr.pixelFormat, ssr.width, ssr.height, 0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                       &planar_out);
        [c setComputePipelineState:planar_kernel(0)];
        [c setTexture:ssr atIndex:0];
        [c setTexture:aux atIndex:1];
        [c setTexture:depth atIndex:2];
        [c setTexture:planar_color atIndex:3];
        [c setTexture:planar_depth atIndex:4];
        [c setTexture:planar_out atIndex:5];
        [c setBytes:&a length:sizeof a atIndex:0];
        [c dispatchThreadgroups:MTLSizeMake((ssr.width + 7) / 8, (ssr.height + 7) / 8, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }
    id<MTLBuffer> __strong *b = &planar_samples[frames % 4];
    if (!*b) *b = [mtl newBufferWithLength:2 * PLANAR_SAMPLES * sizeof(float) options:MTLResourceStorageModeShared];
    mtl4_track(*b);
    [c setComputePipelineState:planar_kernel(1)];
    [c setTexture:depth atIndex:0];
    [c setTexture:info atIndex:1];
    [c setBuffer:*b offset:0 atIndex:1];
    [c setBytes:&a length:sizeof a atIndex:0];
    [c dispatchAlongside:MTLSizeMake(4, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c endEncoding];
    if (planar_live) planar_dump(planar_out, "planar_refl");
    return planar_live ? planar_out : ssr;
}
