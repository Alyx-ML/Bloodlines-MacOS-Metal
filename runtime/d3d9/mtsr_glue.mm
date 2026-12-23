// MTSR (temporal super resolution, ../MTSR beside native/) behind two C functions for
// metal_render.m, which is C and Objective-C and can't include its C++ header. Built into the
// game only, by link_boot.sh when ../MTSR/lib/libMTSR.a is there; without it these
// functions are null (weak, link_boot.sh's -U) and the game offers no MTSR.
#import <Metal/Metal.h>
#include <MTSR.h>
#include <optional>
#include <stdio.h>
#include <string>

// metal_render.m's struct bl_mtsr_frame, laid out the same.
struct bl_mtsr_frame {
    __unsafe_unretained id<MTLTexture> color, depth, motion, reactive, output;
    uint32_t render_w, render_h;
    float jitter_x, jitter_y, motion_scale_x, motion_scale_y, near_z, far_z, sharpness;
    bool reset;
};

// The upscaler in an object, so metal_render.m holds it like MetalFX's scaler and lets it go
// with fx_retire once no frame in flight still uses it (Metal 4 command buffers keep nothing
// alive, and the destructor frees its textures at once).
@interface BLMTSR : NSObject {
@public
    std::optional<mtsr::Upscaler> up;
}
@end
@implementation BLMTSR
@end

// An upscaler for a render_w x render_h picture brought to display_w x display_h, depth
// Depth32Float with 0 near, the reactive mask always given. nil with `why` filled when it
// can't be made. Its shaders come from MTSR.metallib beside the game (link_boot.sh copies
// it), compiled from source if that one is missing or stale.
extern "C" id bl_mtsr_create(id<MTLDevice> device, id<MTL4Compiler> compiler, uint32_t render_w, uint32_t render_h,
                             uint32_t display_w, uint32_t display_h, uint32_t frames_in_flight, char *why, size_t n)
{
    mtsr::Config cfg;
    cfg.maxRenderWidth = render_w, cfg.maxRenderHeight = render_h;
    cfg.displayWidth = display_w, cfg.displayHeight = display_h;
    cfg.reversedZ = false;
    cfg.depthIsDepthFormat = true;
    cfg.reactiveMask = true;
    cfg.framesInFlight = frames_in_flight;
    std::string log;
    auto made = mtsr::Upscaler::create(device, compiler, cfg, &log);
    if (!made) {
        static const char *const errors[] = {"not a Metal 4 GPU", "a size it refuses", "its shaders did not compile",
                                             "its pipelines were not made", "its textures were not made"};
        unsigned e = (unsigned)made.error();
        snprintf(why, n, "%s%s%s", e < 5 ? errors[e] : "unknown error", log.empty() ? "" : ": ", log.c_str());
        return nil;
    }
    if (!log.empty()) fprintf(stderr, "[metal] MTSR: %s\n", log.c_str());
    BLMTSR *o = [BLMTSR new];
    o->up.emplace(std::move(*made));
    return o;
}

extern "C" void bl_mtsr_encode(id upscaler, id<MTL4CommandBuffer> cb, const struct bl_mtsr_frame *f)
{
    mtsr::FrameInputs in;
    in.color = f->color, in.depth = f->depth, in.motion = f->motion, in.reactive = f->reactive, in.output = f->output;
    in.renderWidth = f->render_w, in.renderHeight = f->render_h;
    in.jitterX = f->jitter_x, in.jitterY = f->jitter_y;
    in.motionScaleX = f->motion_scale_x, in.motionScaleY = f->motion_scale_y;
    in.cameraNear = f->near_z, in.cameraFar = f->far_z;
    in.preExposure = 1;
    in.sharpness = f->sharpness;
    in.reset = f->reset;
    ((BLMTSR *)upscaler)->up->encode(cb, in);
}
