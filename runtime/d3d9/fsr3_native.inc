// --- FSR 3 at native resolution ---
// AMD's FSR 3 upscaler run at 1:1: the anti-aliasing when the Upscaler is None (no menu
// entry of its own). Its shaders are AMD's (third_party/fsr3, MIT), turned into Metal by
// tools/fsr3_to_metal.py (fsr3_shaders.h); this is the part of AMD's host code
// (ffx_fsr3upscaler.cpp) it needs: its textures, their clears, the constants and the seven
// passes in its order. The reactive mask is the world view's see-through draws'
// (reactive_texture), with where the ambient occlusion changed (fsr3_react); no transparency mask; the exposure left to it (1); no sharpening of
// its own (taa_copy's follows).
// Included in metal_render.m, before taa_setup.

#include "fsr3_shaders.h"

// The constants, as the shaders' cbFSR3Upscaler and cbSPD lay them out.
struct fsr3_cb {
    int32_t render[2], prev_render[2], upscale[2], prev_upscale[2], max_render[2], max_upscale[2];
    float device_to_view[4];
    float jitter[2], prev_jitter[2], mv_scale[2], downscale[2], mv_jitter_cancel[2];
    float tan_half_fov, jitter_phases, delta_time, delta_pre_exposure, metres, frame_index;
    float velocity, reactiveness, shading_change, accumulation_per_frame, min_disocclusion_accumulation;
    float pad[3];
};
struct fsr3_spd { uint32_t mips, groups, offset[2], size[2]; };

static struct {
    NSUInteger w, h;
    id<MTLComputePipelineState> k[FSR3_PASSES], clear, fill, depth, ao_react;
    id<MTLTexture> depth_f, intermediate, luma[2], dilated_depth, dilated_mv, far_mip1, frame_info, spd_mips,
        spd_level[6], exposure, no_mask, accum[2], shading, new_locks, up[2], luma_hist[2], reactive, recon,
        spd_count, react;
    id<MTLBuffer> recon_buf, spd_count_buf;
    unsigned frame;  // since the textures were made: which of each pair is this frame's
    int fresh;       // nothing run yet: the histories cleared first
    int react_on;    // this frame's reactive mask is `react` (the occlusion's change in it)
    float prev_jitter[2];
    int32_t prev_size[2];
    double last_time;
    float index;
} fsr3;

static id<MTLTexture> fsr3_texture(MTLPixelFormat pf, NSUInteger w, NSUInteger h, int mips, NSString *label)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h
                                                                              mipmapped:mips != 0];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [mtl newTextureWithDescriptor:td];
    if (!t) bl_fatal("FSR 3: no %s texture (%lux%lu)", label.UTF8String, (unsigned long)w, (unsigned long)h);
    t.label = label;
    return t;
}

// A 32-bit texture over a buffer, for the passes' atomic writes (spirv-cross does them on
// the buffer, rows FSR3_ROW_ALIGN bytes apart, and reads the texture).
static id<MTLTexture> fsr3_atomic_texture(NSUInteger w, NSUInteger h, id<MTLBuffer> __strong *buf, NSString *label)
{
    NSUInteger row = (w * 4 + FSR3_ROW_ALIGN - 1) / FSR3_ROW_ALIGN * FSR3_ROW_ALIGN;
    *buf = [mtl newBufferWithLength:row * h options:MTLResourceStorageModePrivate];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:w
                                                                                 height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [*buf newTextureWithDescriptor:td offset:0 bytesPerRow:row];
    if (!*buf || !t) bl_fatal("FSR 3: no %s (%lux%lu)", label.UTF8String, (unsigned long)w, (unsigned long)h);
    (*buf).label = t.label = label;
    return t;
}

static void fsr3_kernels(void)
{
    if (fsr3.clear) return;
    for (int p = 0; p < FSR3_PASSES; p++) {
        NSError *error = nil;
        id<MTLLibrary> lib = [mtl newLibraryWithSource:@(fsr3_passes[p].source) options:nil error:&error];
        if (!lib) bl_fatal("FSR 3 %s shader: %s", fsr3_passes[p].kernel, error.localizedDescription.UTF8String);
        kernel_of(lib, @(fsr3_passes[p].kernel), &fsr3.k[p]);
    }
    NSError *error = nil;
    id<MTLLibrary> lib = [mtl newLibraryWithSource:@(fsr3_helpers) options:nil error:&error];
    if (!lib) bl_fatal("FSR 3 helper shader: %s", error.localizedDescription.UTF8String);
    kernel_of(lib, @"fsr3_clear", &fsr3.clear);
    kernel_of(lib, @"fsr3_fill", &fsr3.fill);
    kernel_of(lib, @"fsr3_depth", &fsr3.depth);
    kernel_of(ao_library(), @"ao_react", &fsr3.ao_react);
}

// taa_setup's for FSR 3: its four textures (an output it can write) and FSR 3's own.
static void fsr3_setup(NSUInteger w, NSUInteger h)
{
    fsr3_kernels();
    MTLPixelFormat pf[4] = {MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRG16Float,
                            MTLPixelFormatDepth32Float};
    id<MTLTexture> __strong *t[4] = {&taa_in, &taa_out, &taa_mv, &taa_z};
    static NSString *const labels[4] = {@"FSR 3 input", @"FSR 3 output", @"FSR 3 motion", @"FSR 3 depth"};
    for (int i = 0; i < 4; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf[i] width:w height:h
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (i == 1 ? MTLTextureUsageShaderWrite : 0);
        td.storageMode = MTLStorageModePrivate;
        *t[i] = [mtl newTextureWithDescriptor:td];
        (*t[i]).label = labels[i];
    }
    NSUInteger hw = w / 2, hh = h / 2;
    fsr3.w = w, fsr3.h = h;
    fsr3.depth_f = fsr3_texture(MTLPixelFormatR32Float, w, h, 0, @"FSR 3 depth copy");
    fsr3.intermediate = fsr3_texture(MTLPixelFormatR16Float, w, h, 0, @"FSR 3 farthest depth / instability");
    for (int i = 0; i < 2; i++) {
        fsr3.luma[i] = fsr3_texture(MTLPixelFormatR16Float, w, h, 0, @"FSR 3 luma");
        fsr3.accum[i] = fsr3_texture(MTLPixelFormatR8Unorm, w, h, 0, @"FSR 3 accumulation");
        fsr3.up[i] = fsr3_texture(MTLPixelFormatRGBA16Float, w, h, 0, @"FSR 3 history");
        fsr3.luma_hist[i] = fsr3_texture(MTLPixelFormatRGBA16Float, w, h, 0, @"FSR 3 luma history");
    }
    fsr3.dilated_depth = fsr3_texture(MTLPixelFormatR32Float, w, h, 0, @"FSR 3 dilated depth");
    fsr3.dilated_mv = fsr3_texture(MTLPixelFormatRG16Float, w, h, 0, @"FSR 3 dilated motion");
    fsr3.far_mip1 = fsr3_texture(MTLPixelFormatR16Float, hw, hh, 0, @"FSR 3 farthest depth mip 1");
    fsr3.frame_info = fsr3_texture(MTLPixelFormatRGBA32Float, 1, 1, 0, @"FSR 3 frame info");
    fsr3.spd_mips = fsr3_texture(MTLPixelFormatRG16Float, hw, hh, 1, @"FSR 3 shading change pyramid");
    for (NSUInteger l = 0; l < 6; l++)
        fsr3.spd_level[l] = [fsr3.spd_mips newTextureViewWithPixelFormat:MTLPixelFormatRG16Float
                                                            textureType:MTLTextureType2D
                                                                 levels:NSMakeRange(MIN(l, fsr3.spd_mips.mipmapLevelCount - 1), 1)
                                                                 slices:NSMakeRange(0, 1)];
    fsr3.exposure = fsr3_texture(MTLPixelFormatRG32Float, 1, 1, 0, @"FSR 3 exposure");
    // The masks are read a pixel at a time, so whole-picture ones (out of bounds is not 0 in Metal).
    fsr3.no_mask = fsr3_texture(MTLPixelFormatR8Unorm, w, h, 0, @"FSR 3 no mask");
    fsr3.shading = fsr3_texture(MTLPixelFormatR8Unorm, hw, hh, 0, @"FSR 3 shading change");
    fsr3.new_locks = fsr3_texture(MTLPixelFormatR8Unorm, w, h, 0, @"FSR 3 new locks");
    fsr3.react = fsr3_texture(MTLPixelFormatR8Unorm, w, h, 0, @"FSR 3 reactive mask with the occlusion");
    fsr3.reactive = fsr3_texture(MTLPixelFormatRGBA8Unorm, w, h, 0, @"FSR 3 dilated reactive masks");
    fsr3.recon = fsr3_atomic_texture(w, h, &fsr3.recon_buf, @"FSR 3 previous nearest depth");
    fsr3.spd_count = fsr3_atomic_texture(1, 1, &fsr3.spd_count_buf, @"FSR 3 pyramid counter");
    fsr3.frame = 0, fsr3.fresh = 1, fsr3.index = 0, fsr3.last_time = 0;
    fsr3.prev_size[0] = (int32_t)w, fsr3.prev_size[1] = (int32_t)h;
    fsr3.prev_jitter[0] = fsr3.prev_jitter[1] = 0;
    taa_reset = 1;
    fprintf(stderr, "[metal] TAA: FSR 3 at native resolution, %lux%lu\n", (unsigned long)w, (unsigned long)h);
}

static MTLSize fsr3_groups(NSUInteger w, NSUInteger h, NSUInteger gw, NSUInteger gh)
{
    return MTLSizeMake((w + gw - 1) / gw, (h + gh - 1) / gh, 1);
}

static void fsr3_clear_to(BLCompute *e, id<MTLTexture> t, float r, float g, float b, float a)
{
    float v[4] = {r, g, b, a};
    [e setComputePipelineState:fsr3.clear];
    [e setTexture:t atIndex:0];
    [e setBytes:v length:sizeof v atIndex:0];
    [e dispatchThreadgroups:fsr3_groups(t.width, t.height, 8, 8) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

static void fsr3_fill_with(BLCompute *e, id<MTLBuffer> b, uint32_t value)
{
    uint32_t vn[2] = {value, (uint32_t)(b.length / 4)};
    [e setComputePipelineState:fsr3.fill];
    [e setBuffer:b offset:0 atIndex:0];
    [e setBytes:vn length:sizeof vn atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake((vn[1] + 255) / 256, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
}

// What each of the shaders' textures and buffers is this frame.
static id fsr3_resource(const char *n, int cur, id<MTLTexture> out)
{
    int odd = cur;  // which of each pair this frame writes is the other one
    static const struct { const char *name; int what; } map[] = {
        {"r_input_depth", 0}, {"r_input_color_jittered", 1}, {"r_input_motion_vectors", 2},
        {"rw_farthest_depth", 3}, {"r_farthest_depth", 3}, {"rw_luma_instability", 3}, {"r_luma_instability", 3},
        {"rw_current_luma", 4}, {"r_current_luma", 4}, {"r_previous_luma", 5},
        {"rw_reconstructed_previous_nearest_depth", 6}, {"r_reconstructed_previous_nearest_depth", 6},
        {"rw_reconstructed_previous_nearest_depth_atomic", 7},
        {"rw_dilated_depth", 8}, {"r_dilated_depth", 8}, {"rw_dilated_motion_vectors", 9}, {"r_dilated_motion_vectors", 9},
        {"rw_farthest_depth_mip1", 10}, {"r_farthest_depth_mip1", 10}, {"rw_frame_info", 11},
        {"rw_spd_mip0", 20}, {"rw_spd_mip1", 21}, {"rw_spd_mip2", 22}, {"rw_spd_mip3", 23}, {"rw_spd_mip4", 24},
        {"rw_spd_mip5", 25}, {"r_spd_mips", 12}, {"rw_spd_global_atomic", 13}, {"rw_spd_global_atomic_atomic", 14},
        {"r_input_exposure", 15}, {"rw_shading_change", 16}, {"r_shading_change", 16},
        {"r_reactive_mask", 27}, {"r_transparency_and_composition_mask", 17},
        {"r_accumulation", 30}, {"rw_accumulation", 31}, {"rw_new_locks", 18},
        {"rw_dilated_reactive_masks", 19}, {"r_dilated_reactive_masks", 19},
        {"r_luma_history", 32}, {"rw_luma_history", 33}, {"r_internal_upscaled_color", 34},
        {"rw_internal_upscaled_color", 35}, {"rw_upscaled_output", 26},
    };
    for (size_t i = 0; i < sizeof map / sizeof map[0]; i++) {
        if (strcmp(map[i].name, n)) continue;
        switch (map[i].what) {
        case 0: return fsr3.depth_f;
        case 1: return taa_in;
        case 2: return taa_mv;
        case 3: return fsr3.intermediate;
        case 4: return fsr3.luma[odd];
        case 5: return fsr3.luma[!odd];
        case 6: return fsr3.recon;
        case 7: return fsr3.recon_buf;
        case 8: return fsr3.dilated_depth;
        case 9: return fsr3.dilated_mv;
        case 10: return fsr3.far_mip1;
        case 11: return fsr3.frame_info;
        case 12: return fsr3.spd_mips;
        case 13: return fsr3.spd_count;
        case 14: return fsr3.spd_count_buf;
        case 15: return fsr3.exposure;
        case 16: return fsr3.shading;
        case 17: return fsr3.no_mask;
        case 18: return fsr3.new_locks;
        case 19: return fsr3.reactive;
        case 26: return out;
        case 27: {  // the world view's see-through draws, when this frame drew them (reactive_texture)
            if (fsr3.react_on) return fsr3.react;  // with the occlusion's change (fsr3_react)
            id<MTLTexture> r = reactive_frame == frames ? reactive_texture(taa_in) : nil;
            return r && r.width == fsr3.w && r.height == fsr3.h ? r : fsr3.no_mask;
        }
        case 30: return fsr3.accum[odd];   // read: last frame's
        case 31: return fsr3.accum[!odd];  // written
        case 32: return fsr3.luma_hist[odd];
        case 33: return fsr3.luma_hist[!odd];
        case 34: return fsr3.up[odd];
        case 35: return fsr3.up[!odd];
        default: return fsr3.spd_level[map[i].what - 20];
        }
    }
    bl_fatal("FSR 3: the shaders use %s, which it has nothing for", n);
}

// One pass: its kernel, everything it binds by name, then its threadgroups.
static void fsr3_pass(BLCompute *e, int p, const struct fsr3_cb *cb, const struct fsr3_spd *spd, int cur,
                      id<MTLTexture> out, MTLSize groups)
{
    const struct fsr3_pass *ps = &fsr3_passes[p];
    [e setComputePipelineState:fsr3.k[p]];
    for (int i = 0; i < 16 && ps->binds[i].name; i++) {
        const struct fsr3_bind *b = &ps->binds[i];
        if (!strcmp(b->name, "cbFSR3Upscaler")) [e setBytes:cb length:sizeof *cb atIndex:b->index];
        else if (!strcmp(b->name, "cbSPD")) [e setBytes:spd length:sizeof *spd atIndex:b->index];
        else if (b->kind == 'b') [e setBuffer:fsr3_resource(b->name, cur, out) offset:0 atIndex:b->index];
        else [e setTexture:fsr3_resource(b->name, cur, out) atIndex:b->index];
    }
    [e dispatchThreadgroups:groups threadsPerThreadgroup:MTLSizeMake(ps->group[0], ps->group[1], ps->group[2])];
}

// The reactive mask with the occlusion's change (ao_react) into fsr3.react, when this
// frame and the one before applied the occlusion at this size; else the mask stays the
// see-through draws' alone.
static void fsr3_react(BLCompute *e, int reset)
{
    NSUInteger w = fsr3.w, h = fsr3.h;
    fsr3.react_on = !reset && ao_now_frame == frames && ao_before_frame == frames - 1 && ao_now && ao_before &&
                    ao_now.width == w && ao_now.height == h && ao_before.width == w && ao_before.height == h;
    if (!fsr3.react_on) return;
    LOG_ONCE("[metal] FSR 3: the occlusion's change in its reactive mask\n");
    id<MTLTexture> seen = reactive_frame == frames ? reactive_texture(taa_in) : nil;
    if (seen && (seen.width != w || seen.height != h)) seen = nil;
    float has_seen = seen != nil;
    [e setComputePipelineState:fsr3.ao_react];
    [e setTexture:ao_now atIndex:0];
    [e setTexture:ao_before atIndex:1];
    [e setTexture:taa_mv atIndex:2];
    [e setTexture:seen ? seen : ao_now atIndex:3];
    [e setTexture:fsr3.react atIndex:4];
    [e setBytes:&ao_now_params length:sizeof ao_now_params atIndex:0];
    [e setBytes:&has_seen length:sizeof has_seen atIndex:1];
    [e dispatchThreadgroups:fsr3_groups(w, h, 8, 8) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

// taa_resolve's for FSR 3: taa_in, taa_mv and taa_z (filled) into out, the same size.
static void fsr3_encode(id<MTLTexture> out, float jx, float jy, int reset)
{
    NSUInteger w = fsr3.w, h = fsr3.h;
    int cur = fsr3.frame & 1;
    reset |= fsr3.fresh;
    struct fsr3_cb cb = {{(int32_t)w, (int32_t)h}, {fsr3.prev_size[0], fsr3.prev_size[1]}, {(int32_t)w, (int32_t)h},
                         {fsr3.prev_size[0], fsr3.prev_size[1]}, {(int32_t)w, (int32_t)h}, {(int32_t)w, (int32_t)h}};
    // The game's depth d = alpha + beta / w (0 near, 1 far): FSR 3's view depth beta / (d - alpha).
    float p00 = fabsf(view_proj.p00), p11 = fabsf(view_proj.p11);
    cb.device_to_view[0] = view_proj.alpha, cb.device_to_view[1] = view_proj.beta;
    cb.device_to_view[2] = p00 > 0 ? 1 / p00 : 1, cb.device_to_view[3] = p11 > 0 ? 1 / p11 : 1;
    cb.jitter[0] = jx, cb.jitter[1] = jy;
    cb.prev_jitter[0] = fsr3.prev_jitter[0], cb.prev_jitter[1] = fsr3.prev_jitter[1];
    cb.mv_scale[0] = cb.mv_scale[1] = 1;  // taa_mv is in parts of the picture already
    cb.downscale[0] = cb.downscale[1] = 1;
    cb.tan_half_fov = cb.device_to_view[2];
    cb.jitter_phases = 8;  // AMD's count at 1:1 (and taa_frame_end's)
    double now = CFAbsoluteTimeGetCurrent();
    cb.delta_time = fsr3.last_time > 0 ? (float)fmin(fmax(now - fsr3.last_time, 0), 1) : 1.0f / 60;
    fsr3.last_time = now;
    cb.delta_pre_exposure = 1;
    cb.metres = 0.0254f;  // the game's units are inches
    fsr3.index = reset ? 0 : fsr3.index + 1;
    cb.frame_index = fsr3.index;
    cb.velocity = cb.reactiveness = cb.shading_change = 1;
    cb.accumulation_per_frame = 1.0f / 3, cb.min_disocclusion_accumulation = -1.0f / 3;
    // The pyramids (AMD's ffxSpdSetup for the whole picture).
    uint32_t gx = (uint32_t)(w - 1) / 64 + 1, gy = (uint32_t)(h - 1) / 64 + 1;
    struct fsr3_spd spd = {(uint32_t)fmin(floor(log2((double)MAX(w, h))), 12), gx * gy, {0, 0}, {(uint32_t)w, (uint32_t)h}};

    mtl4_track(fsr3.recon_buf), mtl4_track(fsr3.spd_count_buf), mtl4_track(fsr3.spd_mips);
    BLCompute *e = stat_compute(__func__);
    if (fsr3.fresh) {
        for (int i = 0; i < 2; i++) fsr3_clear_to(e, fsr3.accum[i], 0, 0, 0, 0), fsr3_clear_to(e, fsr3.luma[i], 0, 0, 0, 0);
        fsr3_clear_to(e, fsr3.exposure, 0, 0, 0, 0);  // none: 1
        fsr3_clear_to(e, fsr3.no_mask, 0, 0, 0, 0);
        fsr3.fresh = 0;
    }
    if (reset) {
        fsr3_clear_to(e, fsr3.accum[cur], 0, 0, 0, 0);
        fsr3_clear_to(e, fsr3.frame_info, -1, 1, 0, 0);
    }
    union { float f; uint32_t u; } far = {1.0f};
    fsr3_fill_with(e, fsr3.recon_buf, far.u);  // the farthest, for the nearest-depth minimum
    fsr3_fill_with(e, fsr3.spd_count_buf, 0);
    for (int l = 0; l < 6; l++)
        if ((NSUInteger)l < fsr3.spd_mips.mipmapLevelCount) fsr3_clear_to(e, fsr3.spd_level[l], 0, 0, 0, 0);
    // The depth as a plain texture for the shaders.
    [e setComputePipelineState:fsr3.depth];
    [e setTexture:taa_z atIndex:0];
    [e setTexture:fsr3.depth_f atIndex:1];
    [e dispatchThreadgroups:fsr3_groups(w, h, 8, 8) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

    fsr3_react(e, reset);
    MTLSize src = fsr3_groups(w, h, 8, 8), pyr = MTLSizeMake(gx, gy, 1);
    MTLSize half = MTLSizeMake(((NSUInteger)(w * 0.5f) + 7) / 8, ((NSUInteger)(h * 0.5f) + 7) / 8, 1);
    fsr3_pass(e, FSR3_PREPARE_INPUTS, &cb, &spd, cur, out, src);
    fsr3_pass(e, FSR3_LUMA_PYRAMID, &cb, &spd, cur, out, pyr);
    fsr3_fill_with(e, fsr3.spd_count_buf, 0);  // the second pyramid counts again from 0
    fsr3_pass(e, FSR3_SHADING_CHANGE_PYRAMID, &cb, &spd, cur, out, pyr);
    fsr3_pass(e, FSR3_SHADING_CHANGE, &cb, &spd, cur, out, half);
    fsr3_pass(e, FSR3_PREPARE_REACTIVITY, &cb, &spd, cur, out, src);
    fsr3_pass(e, FSR3_LUMA_INSTABILITY, &cb, &spd, cur, out, src);
    fsr3_pass(e, FSR3_ACCUMULATE, &cb, &spd, cur, out, src);
    [e endEncoding];

    fsr3.prev_jitter[0] = jx, fsr3.prev_jitter[1] = jy;
    fsr3.prev_size[0] = (int32_t)w, fsr3.prev_size[1] = (int32_t)h;
    fsr3.frame++;
}
