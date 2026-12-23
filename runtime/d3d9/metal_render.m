// Metal renderer behind the D3D9 device.
//
// Render targets and depth buffers are Metal textures; a render pass stays open while
// the bound targets stay the same. A Clear() covering the whole target becomes the next
// pass's load action, a partial one draws a quad. Draws translate the D3D9 state into
// cached pipeline, depth-stencil and sampler states; shaders go through
// d3d9_shader.c. Dynamic vertex buffers, user-pointer draws and all index data are
// copied per draw into per-frame upload buffers, so later guest writes cannot change
// what an earlier draw reads; static vertex buffers live in MTLBuffers refreshed on
// Unlock. Present() copies the back buffer to the window's CAMetalLayer when there is
// a window (BL_WINDOW=1), otherwise the frame stays offscreen.
//
// Debug environment:
//   BL_MAX_FRAMES=n          exit after n presented frames
//   BL_CLICKS="f:x,y ..."    left clicks at game pixels x,y from frame f (bl_cocoa.m)
//   BL_DUMP_FRAME=n[,m...]   write frame n's back buffer to BL_DUMP_DIR/frame_<n>.png, and the last
//                            offscreen target (e.g. the shadow atlas) to frame_<n>_rt.png
//   BL_DUMP_DIR=dir          (default: current directory)
//   BL_DARK_LOG=1            log frames much darker than the one before (and write the first
//                            ten to BL_DUMP_DIR/dark_<n>.png)
//   BL_DRAW_STATS=n[+k]      log the draws of frame n (and the k-1 frames after it)
//   BL_DRAW_DUMP=n[,m...]    log the vertices, constants and shaders of draws n, m...; with "p<count>[:k]",
//                            of the k-th (default first) draw in frame BL_DRAW_STATS with that many primitives
//                            (with BL_DUMP_DIR, its 32-bit textures are also written as PNGs, and an indexed
//                            draw's stream-0 vertices and indices as draw_<n>_mesh.bin); with
//                            "lightmap", of the first draw in that frame reading a lightmap page unsmoothed
//   BL_TEX_STATS=1           with BL_DRAW_STATS, log the mean brightness of each 32-bit texture drawn
//   BL_SHADOW_SHOW=1         draw shadow receivers opaque instead of darkening
//   BL_FPS_MAX=n             with a window, present at most n frames a second (default 60, 0 = no cap)
//   BL_MOVIE_DUMP=1          write frame 60 of each GDI-drawn movie to BL_DUMP_DIR
//   BL_SHADER_EARLY=0        compile shaders only when a draw first needs them
//   BL_SHADER_STATS=1        log frames that wait for shader or pipeline builds
//   BL_DEEP_COLOR=0          8-bit back buffer and window (default: 16-bit back buffer, 10-bit window)
//   BL_PACING=0              plain presents, even on screens whose refresh is a multiple of the cap
//   BL_METAL_HUD=0|1         Apple's Metal performance HUD (frame rate, GPU time, memory) over the
//                            window, over the options' check box; read at start
//   BL_FRAMEGEN=0|1          frame generation over the options' check box: a picture between each two
//                            of the game's, so a screen at twice the cap shows twice as many (the frame
//                            generation section); headless, with BL_DUMP_DIR, BL_DUMP_FRAME also writes
//                            frame_<n>_between.png
//   BL_PACING_STATS=1        log how many refreshes apart frames reach the screen
//   BL_FULLSCREEN=0|1        start in a window or full screen (default: what the game asks for)
//                            until a Display Mode is picked on the Video tab
//   BL_WIDESCREEN=stretch    keep the game's 4:3 projection on wider modes (default: corrected)
//   BL_ANISO=n               anisotropic filtering for filtered mipmapped textures (default 16, 1 = off)
//   BL_AO=0|1|show           ambient occlusion (see post_run), over the options' check box;
//                            BL_AO_RADIUS, BL_AO_THICKNESS, BL_AO_STRENGTH tune it
//   BL_SSR=0|1|show|hits     screen-space reflections (see post_run), over the options' check box;
//                            "hits": red the reflection weight, green where rays met the picture,
//                            blue what the cubemaps added; BL_SSR_STRENGTH (default 1) scales them,
//                            BL_SSR_FRESNEL (3) and BL_SSR_BLUR (0.02) tune them; BL_GLOSS scales
//                            the reflections given to materials the game left without (0 none);
//                            BL_PBR=0 leaves out the surfaces' facing and PBRify maps (pbr_map),
//                            BL_PBR_BUMP (default 1) how much their bumps shade the light,
//                            BL_PBR_SPEC (default 1.5) how much the lights shine on them,
//                            BL_POM_DEPTH (default 0.015, 0 off) how deep the parallax of
//                            surfaces with a height map goes, as a share of their texture's
//                            size, BL_POM_DIST (default 1500) how far out it fades,
//                            BL_POM_ROCK (default 2.5) how much deeper rock and cliffs go,
//                            BL_POM_GROUND (default 2) the most roads and pavements go deep, in
//                            world units (inches)
//   BL_HDR=0|1               HDR output on screens that have it (see hdr_present), over the
//                            options' check box; BL_HDR_PEAK (default 4) is the brightest it goes,
//                            times normal white, BL_HDR_HEADROOM stands in for the screen's
//   BL_FOG=0|1               volumetric light: the map's lights in a thin haze (see fog_run), over
//                            the options' check box; BL_FOG_DENSITY (default 0.0002 a world unit)
//                            and BL_FOG_DIST (how far it is traced, default 2000)
//   BL_FULL_TEXTURES=0|1     upscaled textures at full size (1) or a size down (0), over the options'
//                            check box; its default is 1 with more than 12 GB of memory
//   BL_MIST=0|1              the night mist outdoors (see mist_prepare), over the options' check
//                            box; BL_MIST_DENSITY (default 0.0018 a world unit), BL_MIST_HEIGHT (300)
//   BL_DOF=0|1               depth of field (see dof_run), over the options' check box: what lies
//                            far behind the focus soft; in conversations, the one spoken to sharp
//                            and what lies behind soft
//   BL_MBLUR=0|1             motion blur (see mblur_run), over the options' check box: moving
//                            characters and things by their own motion, the view only when it
//                            turns or moves fast
//   BL_SSS=0|1               light scattered under the skin of characters (see skin_run), over the
//                            options' check box ("show": the characters' pixels in red); BL_SSS_WIDTH (world units, default 0.8) and
//                            BL_SSS_STRENGTH (0..1, default 0.8); BL_SSS_SHEEN the skin's shine
//                            (default 3, 0 none); BL_SSS_THROUGH light through thin parts (ears,
//                            nostrils, fingers) lit from behind (default 1, 0 none)
//   BL_SHADOWS=0|1           better character shadows (see the shadows section), over the options'
//                            check box: BL_SHADOW_RES (atlas resolution, 1..4 times, default 4);
//                            BL_PCSS=0|1|show (soft shadows, default on; "show": red the distance
//                            to the caster, green the blockers found, blue the penumbra) with
//                            BL_PCSS_SOFT (penumbra per world unit, 0.03), BL_PCSS_MAX (largest
//                            penumbra, world units, 4), BL_PCSS_SEARCH (blocker search radius, 3);
//                            BL_CONTACT=0|1|show (contact shadows, Bend's screen-space shadows,
//                            default on) with BL_CONTACT_STRENGTH (0..1, 0.5);
//                            BL_PROP_SHADOWS=0|1|show (the map's lights' shadows of its props, default
//                            on; see the object shadows section) with BL_PROP_SHADOWS_STRENGTH (0..1,
//                            0.5), BL_PROP_SHADOWS_RES (texels across each view, 512),
//                            BL_PROP_SHADOWS_NEAR (world units, 12), BL_PROP_SHADOWS_SOFT (the lights'
//                            radius in world units, for the shadows' soft edges, 6);
//                            BL_SHADOWS_AB=n turns the setting over every n frames (comparisons)
//   BL_TAA_JITTER=n          the temporal anti-aliasing's offset (pixels, default 0.5 with MetalFX
//                            at native, 1 upscaling or with None; see the TAA section), negative flips it
//   BL_UPSCALER=u            the temporal scaler (the TAA section), over the Video tab's
//                            drop-down: metalfx (the default), fsr4 (AMD FSR 4, built into
//                            the game when third_party/fsr4metal is there), mtsr (MTSR, built
//                            in when ../MTSR is there)
//                            or none (AMD FSR 3's anti-aliasing at the window's own size,
//                            fsr3_native.inc, whatever BL_UPSCALER_QUALITY says);
//                            BL_FSR4_SHARPNESS (0..1, default 0.8) its own sharpening (RCAS)
//   BL_UPSCALER_QUALITY=q    the world view's resolution, which the scaler brings up to the
//                            window's, over the Video tab's drop-down: native (the window's own,
//                            the default), quality (67%), balanced (59%), performance (50%) or
//                            ultra (33%)
//   BL_SHARPEN=0|1           sharpening of the world view after the anti-aliasing (taa_resolve), over
//                            the options' check box; BL_SHARPEN_STRENGTH (0..1, default 0.3)
//   BL_SKIN_DETAIL=0|1       pores and uneven shine on characters' faces (ps_detail), over the
//                            options' check box; BL_SKIN_DETAIL_STRENGTH (0..2, default 1) and
//                            BL_SKIN_DETAIL_SIZE (texels per pore, default 3), never bigger than
//                            BL_SKIN_DETAIL_MAX on faces (world units, 0.10) or _MAX_BODY on bodies
//                            (0.20); BL_SKIN_DETAIL_BODY (bodies' share of the strength, 0.7)
//   BL_CLOTH_DETAIL=0        no weave on characters' clothes (where the skin mask is not skin;
//                            on by default); BL_CLOTH_DETAIL_STRENGTH (0..2, default 1),
//                            BL_CLOTH_DETAIL_SIZE (texels per thread, 2), never bigger than
//                            BL_CLOTH_DETAIL_MAX (world units, 0.13)
//   BL_ROUND=0|1             characters' split triangles rounded (BL_TESS_ROUND), over the options'
//                            check box
//   BL_GPU_STATS=1          log the mean GPU time per frame every 100 frames (2: also per pass)
//   BL_PROP_TESS=0|1         props split and rounded like characters (BL_TESS per edge; default off)
//   BL_LIGHTMAP_SMOOTH=0|1   the map's baked light read smoothly (see the lightmaps section; default on)
//   BL_REBAKE=0|1            the map's lighting baked again ahead of time (see "the lighting rebake in the game"), over
//                            the options' check box (on until unticked); maps with no bake shipped keep their own
//   BL_BLOOM=0|1|show        bright lights glow (see the bloom section), over the options' check box
//                            (on until unticked); BL_BLOOM_STRENGTH (default 0.35), BL_BLOOM_THRESHOLD (0.6)
//   BL_EXPOSURE=0|1|show     eye adaptation: the view brightens in the dark and dims in bright places
//                            (see the bloom section), over the options' check box (on until unticked);
//                            BL_EXPOSURE_RANGE (lo,hi: 0.8,1.3)
//   BL_BLOOM_AT=n            debugging: bloom and eye adaptation only from frame n
//   BL_SSIL=0|1|show|albedo  bounced light (see the bounced light section), over the options' check
//                            box (on until unticked); albedo shows the surfaces' colour; BL_SSIL_RADIUS (world units, default 384),
//                            BL_SSIL_STRENGTH (default 3), BL_SSIL_BLUR (filter passes, default 4)
//   BL_GI=0|1|show           global illumination, over the options' check box (on until
//                            unticked): light thrown from everything on screen onto everything
//                            near it (see the screen-space global illumination section; "show":
//                            that light alone, on grey); BL_GI_STRENGTH (default 4), BL_GI_AMBIENT
//                            (the game's flat light kept, default 0.3) and BL_GI_GLOW (what glows
//                            gives off its colour times this, default 48)
//   BL_LIGHTMAP_SMOOTH_AT=n  debugging: only from frame n (before and after in one run)
//   BL_UPSCALE=0            the game's own colour textures: no upscales (characters, build/hires)
//   BL_REMODEL=0            the game's own prop models: no remodels (build/remodels)
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import "mtl4.h"
#import <objc/runtime.h>

#include <ctype.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bl_bsp.h"
#include "bl_props.h"
#import "lm_bake.h"
#import "tex_detail.h"
#import "tex_hires.h"
#import "movie_hires.h"
#include <mach-o/dyld.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include "char_remodel.h"
#include "prop_remodel.h"
#include "prop_smooth.h"
#include "ue_scene.h"
#include "bl_cocoa.h"
#include "bl_input.h"
#include "bl_win32.h"
#include "d3d9_shader.h"
#include "d3d9_state.h"

static id<MTLDevice> mtl;
static id<MTL4CommandQueue> queue;
static id<MTL4CommandBuffer> cmd;
static BLRender *enc;
static struct obj *enc_color, *enc_depth;  // targets of the open pass
static int env_detail = -1;  // see detail_bind
static float env_detail_strength = 1.0f, env_shine = 4.0f, env_charlight = 1.0f, env_charlight_min = 0.8f;
static int env_hair_u;  // BL_HAIR_U=1: hair strands run along the textures' u, not v
static float env_hair_fade = 1.0f;  // BL_HAIR_FADE: hair's soft edge, world units (0 off)
static int env_hair_sim = 1;        // BL_HAIR_SIM: strand hair's physics (hair_sim.inc; 0 as animated)
static float env_hair_soft = 0.75f;   // BL_HAIR_SOFT: hair drawn solid above this alpha, blended below (0 off)
static float env_hair_strands = 1.0f; // BL_HAIR_STRANDS: strength of hair's strand pattern
static float env_hair_root = 1.0f;    // BL_HAIR_ROOT: hair darker where it lies on the head
static float env_hair_glow = 1.0f;    // BL_HAIR_GLOW: light through hair from behind
static int env_hair_mesh = 1;         // BL_HAIR_MESH=0: the game's own hair, not the strips made for it
static int env_tess = 3;            // BL_TESS: characters' and props' triangles split this many times per edge (0 off)
// BL_TESS_ROUND: how far characters' split triangles move onto Phong's curve, 0 to 1 (0: not
// split), with the options' "Smooth Characters" box (BL_ROUND). 0.75 puffs faces up enough
// to cover the eyes; 0.25 softens chins and cheeks.
static float env_tess_round = 0.25f;
static int env_round;               // BL_ROUND (the effects table)
static int env_sharpen;             // BL_SHARPEN (the effects table)
static float env_sharpen_strength = 0.3f;  // BL_SHARPEN_STRENGTH
// FSR 4's own sharpening (RCAS), which AMD's driver runs after the model: without it the
// picture is softer than FSR 4 is meant to look (BL_FSR4_SHARPNESS, 0..1).
static float fsr4_sharpness = 0.8f;
static int env_skin_detail;                // BL_SKIN_DETAIL (the effects table)
// Sizes in texels, as they look right on Jeanette; the largest in the world just over
// what 98% of her skin and shirt has (her face's pores up to 0.093 world units, her body's
// 0.196, her shirt's threads 0.131, measured from her model's triangles), so she keeps
// hers and only characters with coarser textures get finer ones.
static float env_skin_detail_strength = 1.0f, env_skin_detail_size = 3.0f;  // BL_SKIN_DETAIL_STRENGTH, _SIZE
static float env_skin_detail_max = 0.10f, env_skin_detail_max_body = 0.20f;  // BL_SKIN_DETAIL_MAX, _MAX_BODY
static float env_skin_detail_body = 0.7f;  // BL_SKIN_DETAIL_BODY: bodies' pores, gentler than faces'
static int env_cloth_detail = 1;            // BL_CLOTH_DETAIL=0: no weave
static float env_cloth_detail_strength = 1.0f, env_cloth_detail_size = 2.0f;  // BL_CLOTH_DETAIL_STRENGTH, _SIZE
static float env_cloth_detail_max = 0.13f;  // BL_CLOTH_DETAIL_MAX
static int env_prop_tess = 0;       // BL_PROP_TESS: props' too (prop_swap_for)
static int env_lightmap_smooth = 1;  // BL_LIGHTMAP_SMOOTH (lightmap_for)
static int env_rebake;               // BL_REBAKE: the lighting baked again (the effects table; lightmap_rebake_begin)
static long env_lightmap_at;         // BL_LIGHTMAP_SMOOTH_AT
static int env_bloom, env_bloom_show, env_exposure, env_exposure_show;  // BL_BLOOM, BL_EXPOSURE (the effects table)
static long env_bloom_at;  // BL_BLOOM_AT
static int env_ssil, env_ssil_show, env_ssil_blur = 5;  // BL_SSIL (the effects table), BL_SSIL_BLUR
static int env_gi;               // BL_GI (the effects table)
static int env_gi_show;          // BL_GI=show: the screen-space global illumination alone (gi_run)
static float env_gi_strength = 4.0f, env_gi_ambient = 0.3f, env_gi_glow = 48.0f;  // BL_GI_STRENGTH, _AMBIENT, _GLOW
static float env_ssil_radius = 2000, env_ssil_strength = 3;
static float env_bloom_strength = 0.35f, env_bloom_threshold = 0.6f, env_exposure_lo = 0.8f, env_exposure_hi = 1.3f;
static float env_glare_strength = 0.8f, env_glare_threshold = 1.0f;  // BL_GLARE_STRENGTH, BL_GLARE_THRESHOLD
static int env_upscale_off;  // BL_UPSCALE=0: the game's own colour textures (characters, tex_hires.h)
static int env_remodel_off;  // BL_REMODEL=0: the game's own prop models (prop_remodel.h)
static int env_sss_eyes = 1;  // BL_SSS_EYES=0: no eye highlights
static int enc_info;                       // and whether it draws reflection info (info_texture)
static int enc_albedo;                     // and the surfaces' own colour (albedo_texture)
static int enc_surface;                    // and the surfaces' facing and roughness (surface_texture)
static int enc_disp;                       // and how far they stand out (disp_texture)
static int enc_reactive;                   // and FSR 3's reactive mask (reactive_texture)
#define REACTIVE_FORMAT MTLPixelFormatR8Unorm
#define SURFACE_FORMAT MTLPixelFormatRGBA16Float
#define DISP_FORMAT MTLPixelFormatRGBA16Float
#define INFO_FORMAT MTLPixelFormatRGBA16Float
#define ALBEDO_FORMAT MTLPixelFormatRGBA8Unorm
static CAMetalLayer *layer;

// Clears waiting for the next pass on these targets.
static struct obj *clear_color_target, *clear_depth_target;
static MTLClearColor clear_color;
static double clear_depth;
static uint32_t clear_stencil;
static int clear_has_depth, clear_has_stencil;

static uint32_t resized_w, resized_h;  // back buffer size (resize comes before init)
// The device's own surfaces (back buffer, depth) and the window's picture are the
// resolution, and macOS scales that picture to the screen. That is the game's own, or one
// applied live from the Video tab (view_w, view_h, bl_render_live_mode; 0 for the game's
// own): then the back buffer and its depth (out_bb, out_ds) are textures of that size and
// the game's draws, laid out for its own size, are scaled to them (set_viewport). The next
// ones are taken up between frames.
static uint32_t view_w, view_h, view_next_w, view_next_h;
static struct obj *out_bb, *out_ds;
void bl_render_output_size(uint32_t *width, uint32_t *height);
static unsigned long frames, draws, frame_draws;
static long max_frames = -1;
static int draw_stats;
static long draw_stats_frame, draw_stats_count = 1;
// Debug switches read once at start-up: getenv() per draw showed up in profiles.
static const char *env_draw_dump, *env_dump_dir;
static int env_tex_stats, env_shadow_show;
static double fps_max;  // frame cap with a window or BL_UE_PLAY (BL_FPS_MAX, default 60; 0 = none)
static int env_pacing, env_pacing_stats;  // BL_PACING (default on), BL_PACING_STATS
// BL_HITCH=ms: log frames that take longer (default 1000), with the time spent this frame
// loading upscaled and PBR textures and character normal maps, copying the game's textures
// to the GPU (the rest: shaders, see
// frame_build_ns); and always a run of slow frames (over 100 ms each) of 2 seconds or more.
static double env_hitch;
static int env_prefetch_off;  // BL_PREFETCH=0: load upscales and normal maps when first drawn
static uint64_t hitch_tex_ns, hitch_pbr_ns;
static uint64_t hitch_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static uint64_t hitch_detail_ns;
static uint64_t hitch_upload_ns;  // copying the game's textures to the GPU (texture_of)
static uint64_t hitch_wait_ns, hitch_present_start;  // waiting for the GPU's frames in flight; present's start
static id<MTLTexture> detail_normal_timed(id<MTLDevice> dev, uint64_t key, uint32_t stamp, uint32_t fills, uint32_t w,
                                          uint32_t h, uint32_t format, const uint8_t *data, uint32_t pitch,
                                          id<MTLTexture> *color)
{
    uint64_t t0 = hitch_now();
    id<MTLTexture> r = bl_detail_normal(dev, key, stamp, fills, w, h, format, data, pitch, color);
    hitch_detail_ns += hitch_now() - t0;
    return r;
}
static int env_aniso;   // forced anisotropy (BL_ANISO, default 16)
static int env_widescreen;  // correct the 4:3 projection on wider modes (BL_WIDESCREEN, default on)
static int frame_has_3d, menu_frame;  // a perspective draw to the back buffer: this frame, the last
static int last_3d;
static int deep_color;  // 16-bit back buffer, 10-bit window (BL_DEEP_COLOR, default on)

// Effects at the end of the world view, before the view model and HUD (post_run):
// ambient occlusion, screen-space reflections, volumetric light and skin.
// view_state: 0 no world view yet this frame, 1 world drawn (view_proj holds its
// projection), 2 done for this frame.
static int env_ao, env_ao_show, env_ssr, env_ssr_show, env_tonemap, env_hdr, env_fog, env_sss, env_sss_show;
static float env_ao_radius, env_ao_strength, env_ao_thickness, env_ao_power, env_ssr_strength, env_ssr_fresnel, env_ssr_blur,
    env_tonemap_expand, env_hdr_peak, env_hdr_headroom, env_fog_density, env_fog_dist, env_sss_width,
    env_sss_strength, env_sss_sheen, env_sss_through;
static int view_state;
static struct { float alpha, beta, p00, p11; } view_proj;
// The camera of that projection: rows giving view x (right), y (up) and depth from a world
// position (dot with xyz, plus w).
static float view_rows[3][4];
static unsigned long view_lights_frame = ~0ul;  // the frame view_lights last ran for; note_projection resets it
static id<MTLTexture> ao_result;  // waiting to be multiplied in at the next pass on the back buffer
static int post_result;           // reflections, fog, skin or tone mapping waiting for that pass too
static void ao_apply(BLRender *e, id<MTLTexture> color, int has_depth);
static void post_apply(BLRender *e, id<MTLTexture> color, int has_depth);
static id<MTLTexture> ao_texture(int i, MTLPixelFormat pf, NSUInteger w, NSUInteger h);
static int rc_on(void);
static int lamps_wanted(void);
static int planar_now, planar_draw_ok;  // planar reflections test (planar_test.inc)
static void planar_run(struct obj *bb, id<MTLTexture> color), planar_drop(void);
static id<MTLTexture> planar_apply(id<MTLTexture> ssr, id<MTLTexture> aux, id<MTLTexture> depth, id<MTLTexture> info);
static int rtr_wanted(void);

// Temporal anti-aliasing (the TAA section): the world view's offset this frame, in pixels
// (y down), and whether post_run left motion vectors for the next pass on the back buffer.
static float taa_jitter[2];
static int taa_pending;
static void taa_note_camera(const float r8[4], const float r9[4], const float r10[4], const float r11[4], float clip_y);
static void taa_forget_camera(void);
static int taa_motion(id<MTLTexture> depth, NSUInteger w, NSUInteger h, NSUInteger ow, NSUInteger oh);
static int taa_resolve(id<MTLTexture> color, id<MTLTexture> out);
static void taa_frame_end(void);

// Upscaling (BL_UPSCALER_QUALITY): the world view is drawn at world_res of the resolution
// (world_size), smaller than the back buffer at the window's pixels. While world_low is set (from present, for a frame after one with a
// world view) the back buffer and its depth buffer (world_bb, world_ds) stand for smaller
// textures of their own, world_color and world_depth: target_texture gives those, and
// what draws to them takes the game's pixels to theirs (set_viewport and the like, from
// the texture's size against the surface's). The pass that ends the world view brings the
// picture up to the window's size, through the temporal scaler (taa_resolve) or, in a
// frame without a camera to go by, stretched; the view model and HUD then draw at full size.
static float world_res = 1;
static int world_low;
// The first world view after a menu (the frame before had none, so it is drawn at full
// size): the temporal scaler is left out for it, rather than made again for that size and
// once more for the next frame's, which took seconds (FSR 4's far longer) after every menu.
static int world_after_menu;
// The upscaler and its quality, chosen with the Video tab's dropdowns (bl_vgui.c) and
// saved in the registry like the effects; BL_UPSCALER (metalfx, fsr4, none, mtsr) and
// BL_UPSCALER_QUALITY (native, quality, balanced, performance, ultra), when set, win at
// start. FSR 4 is AMD's (FSR4Metal, built into the game: fsr4_try), MTSR likewise (mtsr_setup). None is AMD's FSR 3
// at the resolution itself, for its anti-aliasing alone (fsr3_native.inc), its picture then
// stretched to the window (taa_resolve); the quality is kept for when an upscaler is chosen again.
enum { UPSCALER_METALFX, UPSCALER_FSR4, UPSCALER_NONE, UPSCALER_MTSR };  // saved by number: add at the end
static int upscaler, upscaler_quality;
// A change from the options menu, taken up between frames (d3d_render_present).
static int upscaler_next = -1, quality_next = -1;
static const char *const upscaler_names[] = {"metalfx", "fsr4", "none", "mtsr"};
static const char *const quality_names[] = {"native", "quality", "balanced", "performance", "ultra"};
static const float quality_res[] = {1, 1 / 1.5f, 1 / 1.7f, 0.5f, 1 / 3.0f};
#define WORLD_RES (upscaler == UPSCALER_NONE ? 1 : quality_res[upscaler_quality])
#define UPSCALER_KEY_VALUE "Upscaler"
#define QUALITY_KEY_VALUE "UpscalerQuality"
#define FSR4_MAX_W 3840  // the largest picture FSR 4 makes
#define FSR4_MAX_H 2160
static void upscaler_settings(void);
static int fsr4_try(char *why, size_t n);
extern id bl_mtsr_create(id<MTLDevice>, id<MTL4Compiler>, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, char *, size_t)
    __attribute__((weak_import));  // mtsr_glue.mm, in the game when ../MTSR is there

static struct obj *world_bb, *world_ds;
static id<MTLTexture> world_color, world_depth;
static int world_color_blank;  // world_color is new: its first pass clears it (see pass)
static id<MTLTexture> target_full(struct obj *o);
static void world_up(struct d3d_state *s, MTL4RenderPassDescriptor *d);
static int dof_now;  // post_run: the depth of field is due at the next pass on the back buffer
static void dof_run(id<MTLTexture> color, id<MTLTexture> depth, MTL4RenderPassDescriptor *d);
static void dof_step(void);
static int mblur_now;  // post_run: the motion blur is due after the temporal scaler (taa_resolve)
static void mblur_run(id<MTLTexture> color, id<MTLTexture> depth);
static void mblur_step(void);
static void rain_draw_held(void);
@class BLRainDraw;
static BLRainDraw *rain_now;  // the held rain draw render_draw is drawing again
static NSMutableArray<BLRainDraw *> *rain_held;
static id<MTLTexture> rain_sheet_hires(struct obj *sheet);
#define RAIN_SIGMA 0.15f  // the drop's bell across its quad, of the quad's width

// The Visual options tab's check boxes (bl_vgui.c, read once a frame by bl_vgui_poll)
// set the effects and save them in the registry. The environment, when set, wins over the
// registry at start; a box the player clicks wins over both from then on.
#define EFFECT_KEY "HKCU\\Software\\Troika\\Vampire\\Native"
enum { BL_EFFECT_AO, BL_EFFECT_SSR, BL_EFFECT_HDR, BL_EFFECT_FOG, BL_EFFECT_SSS, BL_EFFECT_SHADOWS,
       BL_EFFECT_BLOOM, BL_EFFECT_EXPOSURE, BL_EFFECT_SSIL, BL_EFFECT_GI, BL_EFFECT_ROUND, BL_EFFECT_SHARPEN,
       BL_EFFECT_SKIN_DETAIL, BL_EFFECT_COMPASS, BL_EFFECT_WET, BL_EFFECT_GLARE, BL_EFFECT_DOF,
       BL_EFFECT_MBLUR, BL_EFFECT_MIST, BL_EFFECT_FRAMEGEN, BL_EFFECT_METALHUD, BL_EFFECT_REBAKE,
       BL_EFFECT_FULLTEX, BL_EFFECT_SURFDEPTH, BL_EFFECT_RTSHADOWS, BL_EFFECT_RTREFL, BL_EFFECTS };
static int env_mblur;    // motion blur (mblur_run)
static int env_dof;      // depth of field (dof_run)
static int env_shadows;  // the shadows section's switch
static int env_lamps, env_lamps_show;  // the shadows' Raytraced choice: the live lamps (lamps_wanted)
static int env_rtrefl;   // "Raytraced Reflections": the reflections traced (rtr_wanted)
static int env_compass;  // the quest compass (compass_overlay)
static int env_wet;      // wet surfaces where it rains (the rain effects section)
static int env_glare;    // the lamps' glare (the bloom section, glare_run)
static int env_mist;     // the night mist outdoors (mist_prepare, fog_at)
static int env_framegen; // frame generation (fg_note, fg_between)
static int env_fulltex;  // upscaled textures at full size (bl_hires_full_size, tex_hires.m)
static int env_metal_hud; // Apple's Metal performance HUD over the window (ensure_device)
static int env_ssdm;     // the surface depth (bevel_run, the walls' mortar)
static int ssdm_on(void);
static unsigned long wet_rain_frame = ~0ul;  // the last frame the rain was drawn in
static int wet_on(void);
static void wet_note_map(const char *host_path);
static void wet_rain_sheet(struct obj *tex);
// The shadows section (below the stretch copies): the atlas's scale, its receivers, contact shadows.
static struct obj *shadow_atlas;
static int atlas_shaped(const struct obj *tex);
static void shadow_spot(const struct d3d_state *s, int part);
static int shadow_res_wanted(void);
static int obj_scale(const struct obj *o);
static MTLPixelFormat shadow_format_wanted(void);
static void shadow_settings(void);
static void shadow_frame_start(void);
static void shadow_atlas_fit(void);
static int pcss_on(void);
static void shadow_match_depth(struct obj *color, struct obj *depth);
static int contact_on(void);
static id<MTLTexture> contact_result;  // waiting to be multiplied in, like ao_result
static void contact_apply(BLRender *e, id<MTLTexture> color, int has_depth);
static id<MTLTexture> pshadow_result;  // the object shadows, likewise
static void pshadow_apply(BLRender *e, id<MTLTexture> color, int has_depth);
// Off until ticked, except where `def` says otherwise.
static const struct { const char *env, *value; int *on, *show, def; } effects[BL_EFFECTS] = {
    {"BL_AO", "AmbientOcclusion", &env_ao, &env_ao_show},
    {"BL_SSR", "Reflections", &env_ssr, &env_ssr_show},
    {"BL_HDR", "HDR", &env_hdr, NULL},
    {"BL_FOG", "VolumetricLight", &env_fog, NULL},
    {"BL_SSS", "SkinScattering", &env_sss, &env_sss_show},
    {"BL_SHADOWS", "Shadows", &env_shadows, NULL},
    {"BL_BLOOM", "Bloom", &env_bloom, &env_bloom_show, 1},
    {"BL_EXPOSURE", "EyeAdaptation", &env_exposure, &env_exposure_show, 1},
    {"BL_SSIL", "BouncedLight", &env_ssil, &env_ssil_show, 1},
    {"BL_GI", "GlobalIllumination", &env_gi, &env_gi_show, 1},
    {"BL_ROUND", "SmoothCharacters", &env_round, NULL, 1},
    {"BL_SHARPEN", "SharpenAfterAA", &env_sharpen, NULL, 1},
    {"BL_SKIN_DETAIL", "SkinDetail", &env_skin_detail, NULL, 1},
    {"BL_COMPASS", "QuestCompass", &env_compass, NULL, 1},  // a box on the Gameplay tab, not Enhanced
    {"BL_WET", "RainEffects", &env_wet, NULL, 1},
    {"BL_GLARE", "LensGlare", &env_glare, NULL, 1},
    {"BL_DOF", "DepthOfField", &env_dof, NULL, 1},
    {"BL_MBLUR", "MotionBlur", &env_mblur, NULL, 1},
    {"BL_MIST", "NightMist", &env_mist, NULL, 1},
    {"BL_FRAMEGEN", "FrameGeneration", &env_framegen, NULL, 1},
    {"BL_METAL_HUD", "MetalHUD", &env_metal_hud, NULL},
    {"BL_REBAKE", "RebakedLighting", &env_rebake, NULL, 1},
    // Its default is the Mac's memory (effect_settings): off with 8 GB.
    {"BL_FULL_TEXTURES", "FullSizeTextures", &env_fulltex, NULL, 1},
    {"BL_SURFACE_DEPTH", "SurfaceDepth", &env_ssdm, NULL, 1},
    // The Shadows drop-down's "Raytraced" (bl_vgui.c), which also turns BL_SHADOWS on.
    {"BL_LIVE_LAMPS", "RaytracedShadows", &env_lamps, &env_lamps_show},
    {"BL_RT_REFLECTIONS", "RaytracedReflections", &env_rtrefl, NULL},
};
static int effects_loaded;
// Reflections on: the options' "Reflections" (screen space) or "Raytraced Reflections"
// (traced, standing alone: it needs no other box).
static int ssr_on(void) { return env_ssr || env_rtrefl; }
static int builds_background;  // shader variants and pipelines built in the background (shader_function)
void bl_vgui_poll(void);

static void effect_settings(void)
{
    if (effects_loaded) return;
    effects_loaded = 1;
    for (int i = 0; i < BL_EFFECTS; i++) {
        const char *e = getenv(effects[i].env);
        int show = !e ? 0 : !strcmp(e, "show") ? 1 : !strcmp(e, "hits") || !strcmp(e, "albedo") ? 2 : 0;
        if (effects[i].show) *effects[i].show = show;
        // Full-size upscaled textures by default only with more than 12 GB: an 8 GB Mac
        // shares its memory with the GPU, and loads them a size down (bl_hires_full_size).
        int def = i == BL_EFFECT_FULLTEX ? NSProcessInfo.processInfo.physicalMemory > (12ull << 30) : effects[i].def;
        *effects[i].on = e ? atoi(e) != 0 || show : bl_reg_get_dword(EFFECT_KEY, effects[i].value, def) != 0;
    }
}

int bl_effect_enabled(int effect)
{
    effect_settings();
    return effect >= 0 && effect < BL_EFFECTS && *effects[effect].on;
}

int bl_hires_full_size(void) { return bl_effect_enabled(BL_EFFECT_FULLTEX); }

void bl_effect_set(int effect, int on)
{
    effect_settings();
    if (effect < 0 || effect >= BL_EFFECTS) return;
    bl_reg_set_dword(EFFECT_KEY, effects[effect].value, on != 0);
    if ((*effects[effect].on != 0) != (on != 0)) builds_background = 1;  // see shader_function
    if ((*effects[effect].on != 0) != (on != 0))
        fprintf(stderr, "[metal] %s %s (frame %lu)\n", effects[effect].value, on ? "on" : "off", frames);
    *effects[effect].on = on != 0;
    if (!on && effects[effect].show) *effects[effect].show = 0;
}

static int upscaler_pick(const char *env, const char *const *names, int n, int def)
{
    const char *v = getenv(env);
    if (!v) return def;
    for (int i = 0; i < n; i++)
        if (!strcmp(v, names[i])) return i;
    bl_fatal("%s=%s is not one of the choices", env, v);
}

static void upscaler_settings(void)
{
    static int loaded;
    if (loaded) return;
    loaded = 1;
    upscaler = upscaler_pick("BL_UPSCALER", upscaler_names, 4,
                             (int)bl_reg_get_dword(EFFECT_KEY, UPSCALER_KEY_VALUE, UPSCALER_METALFX) % 4);
    upscaler_quality = upscaler_pick("BL_UPSCALER_QUALITY", quality_names, 5,
                                     (int)bl_reg_get_dword(EFFECT_KEY, QUALITY_KEY_VALUE, 0) % 5);
    world_res = WORLD_RES;
}

// For bl_vgui.c: `which` 0 the upscaler (0 MetalFX, 1 FSR 4, 2 none, 3 MTSR), 1 the quality (0
// native .. 4 ultra performance); a choice not yet taken up counts.
int bl_upscaler_get(int which)
{
    upscaler_settings();
    return which ? (quality_next >= 0 ? quality_next : upscaler_quality) : upscaler_next >= 0 ? upscaler_next : upscaler;
}

// Returns 0 when the choice is refused: FSR 4 or MTSR not in this game, FSR 4 that can't load here, or a window bigger
// than it can make. Nothing is saved then, so a bad pick can't stop every later start.
static const char *upscaler_why;  // for the player: why the last choice was refused
const char *bl_upscaler_refused(void) { return upscaler_why; }
#define FSR4_TOO_LARGE "FSR 4 cannot draw more than 3840 x 2160. Choose a smaller resolution first."

// Whether the upscaler chosen can make a picture of this size (the Video tab's resolutions).
int bl_upscaler_fits(uint32_t width, uint32_t height)
{
    return bl_upscaler_get(0) != UPSCALER_FSR4 || (width <= FSR4_MAX_W && height <= FSR4_MAX_H);
}

int bl_upscaler_set(int which, int value)
{
    upscaler_why = NULL;
    upscaler_settings();
    if (which) {
        if (value < 0 || value > 4) return 0;
        quality_next = value;
        bl_reg_set_dword(EFFECT_KEY, QUALITY_KEY_VALUE, (uint32_t)value);
    } else {
        if (value < 0 || value > 3) return 0;
        if (value == UPSCALER_MTSR && !bl_mtsr_create) {
            fprintf(stderr, "[metal] upscaling: MTSR not chosen: this game was built without it (no ../MTSR)\n");
            upscaler_why = "MTSR is not part of this build of the game.";
            return 0;
        }
        if (value == UPSCALER_FSR4) {
            char why[1400] = "";
            CGSize size = layer.drawableSize;
            upscaler_why = "FSR 4 cannot start on this Mac. The Terminal shows the reason.";
            if (size.width > FSR4_MAX_W || size.height > FSR4_MAX_H)
                upscaler_why = FSR4_TOO_LARGE, snprintf(why, sizeof why, "the window is %.0fx%.0f, more than the %dx%d it can make", size.width,
                         size.height, FSR4_MAX_W, FSR4_MAX_H);
            else
                fsr4_try(why, sizeof why);
            if (why[0]) {
                fprintf(stderr, "[metal] upscaling: FSR 4 not chosen: %s\n", why);
                return 0;
            }
            upscaler_why = NULL;
        }
        upscaler_next = value;
        bl_reg_set_dword(EFFECT_KEY, UPSCALER_KEY_VALUE, (uint32_t)value);
    }
    static const char *const shown[] = {"MetalFX", "FSR 4", "none (FSR 3 at full size)", "MTSR"};
    fprintf(stderr, "[metal] upscaling: %s, %s\n", shown[upscaler_next >= 0 ? upscaler_next : upscaler],
            quality_names[quality_next >= 0 ? quality_next : upscaler_quality]);
    return 1;
}

#define LOG_ONCE(...) do { static int once_; if (!once_++) fprintf(stderr, __VA_ARGS__); } while (0)

// --- per-frame upload buffers ------------------------------------------------------

#define FRAMES_IN_FLIGHT 3
#define CHUNK (32u << 20)
static dispatch_semaphore_t in_flight;
static NSMutableArray<id<MTLBuffer>> *chunks[FRAMES_IN_FLIGHT];
static id<MTL4CommandAllocator> allocators[FRAMES_IN_FLIGHT];  // command_buffer
static int frame_slot;
static NSUInteger chunk_index, chunk_used;

static __unsafe_unretained id<MTLBuffer> chunk_buf;  // chunks[frame_slot][chunk_index], nil after a new frame
static uint8_t *chunk_base;
static NSUInteger chunk_len;

// Copies n bytes into this frame's upload space (aligned); returns buffer and offset.
static id<MTLBuffer> upload(const void *data, NSUInteger n, NSUInteger *offset)
{
    chunk_used = (chunk_used + 255) & ~(NSUInteger)255;
    if (chunk_buf && chunk_used + n <= chunk_len) {  // most calls: room in the chunk in use
        if (data) memcpy(chunk_base + chunk_used, data, n);
        *offset = chunk_used;
        chunk_used += n;
        return chunk_buf;
    }
    NSMutableArray<id<MTLBuffer>> *list = chunks[frame_slot];
    if (chunk_index >= list.count || chunk_used + n > list[chunk_index].length) {
        if (chunk_index < list.count && chunk_used) chunk_index++;
        while (chunk_index < list.count && list[chunk_index].length < n) chunk_index++;
        if (chunk_index >= list.count)
            [list addObject:[mtl newBufferWithLength:n > CHUNK ? n : CHUNK options:MTLResourceStorageModeShared]];
        chunk_used = 0;
    }
    id<MTLBuffer> b = list[chunk_index];
    chunk_buf = b, chunk_base = b.contents, chunk_len = b.length;
    if (data) memcpy(chunk_base + chunk_used, data, n);
    *offset = chunk_used;
    chunk_used += n;
    return b;
}

// --- formats and textures --------------------------------------------------------

static int is_depth_format(uint32_t f) { return f >= 70 && f <= 83; }  // D3DFMT_D16_LOCKABLE .. D24FS8

static MTLPixelFormat target_format(uint32_t f)
{
    if (is_depth_format(f)) return MTLPixelFormatDepth32Float_Stencil8;
    switch (f) {
    case 113: return MTLPixelFormatRGBA16Float;  // A16B16G16R16F
    case 36: return MTLPixelFormatRGBA16Unorm;   // A16B16G16R16
    case 34: return MTLPixelFormatRG16Unorm;     // G16R16
    case 114: return MTLPixelFormatR32Float;     // R32F
    case 116: return MTLPixelFormatRGBA32Float;  // A32B32G32R32F
    default: return MTLPixelFormatBGRA8Unorm;    // A8R8G8B8, X8R8G8B8 and the 16-bit RGB formats
    }
}

#define FOURCC(a, b, c, d) ((uint32_t)(a) | (uint32_t)(b) << 8 | (uint32_t)(c) << 16 | (uint32_t)(d) << 24)

// How a D3D texture format is stored: the Metal format, a channel swizzle, and whether
// the texels need converting to BGRA8 on upload.
struct texfmt {
    MTLPixelFormat pf;
    MTLTextureSwizzleChannels swz;
    int convert;  // 0 copy, else the D3D format to expand to BGRA8
    int block;    // bytes per 4x4 block for BC formats
};

static struct texfmt texture_format(uint32_t f)
{
    MTLTextureSwizzleChannels id = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                                  MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha);
    MTLTextureSwizzleChannels rgb1 = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                                    MTLTextureSwizzleBlue, MTLTextureSwizzleOne);
    MTLTextureSwizzleChannels rg11 = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                                    MTLTextureSwizzleOne, MTLTextureSwizzleOne);
    MTLTextureSwizzleChannels r111 = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleOne,
                                                                    MTLTextureSwizzleOne, MTLTextureSwizzleOne);
    switch (f) {
    case 21: return (struct texfmt){MTLPixelFormatBGRA8Unorm, id, 0, 0};
    case 22: return (struct texfmt){MTLPixelFormatBGRA8Unorm, rgb1, 0, 0};
    case 20: case 23: case 24: case 25: case 26: case 27: case 29: case 30: case 31: case 32: case 33: case 52:
        return (struct texfmt){MTLPixelFormatBGRA8Unorm, id, (int)f, 0};
    case 28: return (struct texfmt){MTLPixelFormatA8Unorm, id, 0, 0};
    case 50:  // L8
        return (struct texfmt){MTLPixelFormatR8Unorm,
                               MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                                             MTLTextureSwizzleRed, MTLTextureSwizzleOne), 0, 0};
    case 51:  // A8L8
        return (struct texfmt){MTLPixelFormatRG8Unorm,
                               MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                                             MTLTextureSwizzleRed, MTLTextureSwizzleGreen), 0, 0};
    case 60:  // V8U8
        return (struct texfmt){MTLPixelFormatRG8Snorm,
                               MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                             MTLTextureSwizzleOne, MTLTextureSwizzleOne), 0, 0};
    case 63: return (struct texfmt){MTLPixelFormatRGBA8Snorm, id, 0, 0};  // Q8W8V8U8
    case 36: return (struct texfmt){MTLPixelFormatRGBA16Unorm, id, 0, 0};
    // Two- and one-channel formats read the missing channels as 1, as in D3D9.
    case 34: return (struct texfmt){MTLPixelFormatRG16Unorm, rg11, 0, 0};    // G16R16
    case 111: return (struct texfmt){MTLPixelFormatR16Float, r111, 0, 0};    // R16F
    case 112: return (struct texfmt){MTLPixelFormatRG16Float, rg11, 0, 0};   // G16R16F
    case 113: return (struct texfmt){MTLPixelFormatRGBA16Float, id, 0, 0};
    case 114: return (struct texfmt){MTLPixelFormatR32Float, id, 0, 0};
    case 116: return (struct texfmt){MTLPixelFormatRGBA32Float, id, 0, 0};
    case FOURCC('D', 'X', 'T', '1'): return (struct texfmt){MTLPixelFormatBC1_RGBA, id, 0, 8};
    case FOURCC('D', 'X', 'T', '2'): case FOURCC('D', 'X', 'T', '3'):
        return (struct texfmt){MTLPixelFormatBC2_RGBA, id, 0, 16};
    case FOURCC('D', 'X', 'T', '4'): case FOURCC('D', 'X', 'T', '5'):
        return (struct texfmt){MTLPixelFormatBC3_RGBA, id, 0, 16};
    }
    if (is_depth_format(f)) return (struct texfmt){MTLPixelFormatDepth32Float_Stencil8, id, 0, 0};
    LOG_ONCE("[metal] texture format %u not supported, using BGRA8\n", f);
    return (struct texfmt){MTLPixelFormatBGRA8Unorm, id, 0, 0};
}

static inline uint32_t expand(uint32_t v, int bits) { return bits ? (v * 255 + ((1u << bits) - 1) / 2) / ((1u << bits) - 1) : 255; }

// One row of a 16/24/32-bit D3D format as BGRA8.
static void convert_row(uint32_t f, const uint8_t *src, uint8_t *dst, uint32_t w)
{
    for (uint32_t x = 0; x < w; x++, dst += 4) {
        uint32_t r = 0, g = 0, b = 0, a = 255;
        if (f == 20) {  // R8G8B8 (bytes B, G, R)
            b = src[3 * x], g = src[3 * x + 1], r = src[3 * x + 2];
        } else if (f == 31 || f == 32 || f == 33) {  // A2B10G10R10, A8B8G8R8, X8B8G8R8
            uint32_t v = ((const uint32_t *)src)[x];
            if (f == 31) r = v >> 2 & 255, g = v >> 12 & 255, b = v >> 22 & 255, a = expand(v >> 30, 2);
            else r = v & 255, g = v >> 8 & 255, b = v >> 16 & 255, a = f == 32 ? v >> 24 : 255;
        } else if (f == 52) {  // A4L4
            uint8_t v = src[x];
            r = g = b = expand(v & 15, 4), a = expand(v >> 4, 4);
        } else if (f == 27) {  // R3G3B2
            uint8_t v = src[x];
            r = expand(v >> 5 & 7, 3), g = expand(v >> 2 & 7, 3), b = expand(v & 3, 2);
        } else {
            uint32_t v = ((const uint16_t *)src)[x];
            switch (f) {
            case 23: r = expand(v >> 11, 5), g = expand(v >> 5 & 63, 6), b = expand(v & 31, 5); break;  // R5G6B5
            case 24: case 25:  // X1R5G5B5, A1R5G5B5
                r = expand(v >> 10 & 31, 5), g = expand(v >> 5 & 31, 5), b = expand(v & 31, 5);
                a = f == 25 ? (v >> 15 ? 255 : 0) : 255;
                break;
            case 26: case 30:  // A4R4G4B4, X4R4G4B4
                r = expand(v >> 8 & 15, 4), g = expand(v >> 4 & 15, 4), b = expand(v & 15, 4);
                a = f == 26 ? expand(v >> 12, 4) : 255;
                break;
            case 29: r = expand(v >> 5 & 7, 3), g = expand(v >> 2 & 7, 3), b = expand(v & 3, 2), a = v >> 8; break;
            }
        }
        dst[0] = (uint8_t)b, dst[1] = (uint8_t)g, dst[2] = (uint8_t)r, dst[3] = (uint8_t)a;
    }
}

static id<MTLTexture> target_texture(struct obj *o);

// Uploads one level (2D surface or volume) from guest memory.
static void upload_level(id<MTLTexture> t, struct texfmt tf, struct obj *s, NSUInteger slice, NSUInteger level)
{
    const uint8_t *src = bl_g2h(s->mem);
    MTLRegion r = MTLRegionMake3D(0, 0, 0, s->width, s->height, t.textureType == MTLTextureType3D ? s->depth : 1);
    if (tf.convert) {
        uint32_t row = s->width * 4;
        uint8_t *tmp = malloc((size_t)row * s->height * s->depth);
        for (uint32_t z = 0; z < s->depth; z++)
            for (uint32_t y = 0; y < s->height; y++)
                convert_row((uint32_t)tf.convert, src + z * s->slice + y * s->pitch, tmp + (z * s->height + y) * row,
                            s->width);
        [t replaceRegion:r mipmapLevel:level slice:slice withBytes:tmp bytesPerRow:row bytesPerImage:row * s->height];
        free(tmp);
    } else if (tf.block) {
        // Levels smaller than a block still upload a whole block.
        [t replaceRegion:r mipmapLevel:level slice:slice withBytes:src bytesPerRow:s->pitch bytesPerImage:s->slice];
    } else {
        [t replaceRegion:r mipmapLevel:level slice:slice withBytes:src bytesPerRow:s->pitch bytesPerImage:s->slice];
    }
    s->dirty = 0;
}

static int material_wet(const char *name);

// How much a material the game drew without a reflection cubemap reflects, by its name's
// folder (the game's material types): the share of the screen-space reflections its
// surfaces get head on (more at grazing angles, BL_SSR_FRESNEL). Wood (varnished panels
// and floors), tile and metal; dry hard ground (streets, pavements, asphalt, concrete:
// material_wet's 2) a little, so a fire or a lit window shows in it as a soft glow; walls
// and the rest none. BL_GLOSS scales it (0: none).
#define DRY_GROUND_GLOSS 0.05f
static float material_gloss(const char *name)
{
    static const struct { const char *folder; float gloss; } table[] = {
        {"materials/tile/", 0.10f},
        {"materials/wood/", 0.06f},
        {"materials/metal/", 0.15f},
    };
    static float scale = -1;
    if (scale < 0) scale = getenv("BL_GLOSS") ? (float)atof(getenv("BL_GLOSS")) : 1;
    if (!name || scale <= 0) return 0;
    for (size_t i = 0; i < sizeof table / sizeof *table; i++)
        if (!strncmp(name, table[i].folder, strlen(table[i].folder))) return table[i].gloss * scale;
    return material_wet(name) == 2 ? DRY_GROUND_GLOSS * scale : 0;
}

// How a material takes the rain (the rain effects section), by its name: 2 for hard ground,
// which shines and gathers puddles (streets, pavements, curbs, asphalt, concrete, tile, the
// parking lots' paint: the ground the game's own Santa Monica materials wet, materials
// with the GlobalWetness proxy); 1 for other hard surfaces, which only shine (wood, brick,
// stone, metal, buildings); -1 for soft ones, which stay as they are and keep any surface
// drawn with them dry (grass, dirt, sand, plants, cloth); 0 the rest (dry).
static int material_wet(const char *name)
{
    static const char *const soft[] = {"grass", "dirt", "mud", "sand", "gravel", "shrub", "tree", "vine",
                                       "leaf", "leaves", "foliage", "plant", "moss", "hay", "bush", "hedge",
                                       "flower", "lawn", "soil", "tiretrack", "carpet", "drape", "fabric",
                                       "cloth", "rug", "water", "sky"};
    static const char *const ground[] = {"materials/ground/", "materials/asphalt/", "materials/concrete/",
                                         "materials/tile/", "materials/brick/floor", "materials/decals/structural/park"};
    static const char *const hard[] = {"materials/wood/", "materials/brick/", "materials/stone/", "materials/metal/",
                                       "materials/building/"};
    if (!name) return 0;
    for (size_t i = 0; i < sizeof soft / sizeof *soft; i++)
        for (const char *m = strstr(name, soft[i]); m; m = strstr(m + 1, soft[i]))
            if (!(m > name && m[-1] == 's' && !strcmp(soft[i], "tree"))) return -1;  // not the "tree" in "street"
    for (size_t i = 0; i < sizeof ground / sizeof *ground; i++)
        if (!strncmp(name, ground[i], strlen(ground[i]))) return 2;
    if (strstr(name, "street") || strstr(name, "sidewalk") || strstr(name, "curb")) return 2;
    for (size_t i = 0; i < sizeof hard / sizeof *hard; i++)
        if (!strncmp(name, hard[i], strlen(hard[i]))) return 1;
    return 0;
}

// Rock faces, by name (1): their height maps' relief is deeper than walls' and floors'
// (BL_POM_ROCK times the parallax) and their crevices are shaded in any light (cavity).
// Cliff faces (2) get no parallax: their textures stretch over whole cliffs, so any depth
// is huge and smears; they get fine grain from their own texture instead (ps_surface). Nor does remodelled rock (tools/blender/rock_relief.py), whose relief
// is in its shape.
static float env_pom_rock = 2.5f;  // BL_POM_ROCK
static float env_pom_ground = 2.0f;  // BL_POM_GROUND: the most the ground's (roads') parallax goes deep, in world units
static int draw_remodelled;        // the draw is a remodel's (d3d_render_draw)
static int draw_brush_remodelled;  // a brush entity's (a door with real panels): no parallax on it
static int material_rock(const char *name)
{
    if (!name) return 0;
    return strstr(name, "cliff") || strstr(name, "bluff") ? 2 : strstr(name, "rock") ? 1 : 0;
}

// The PBRify normal and roughness map for the texture the game calls `name`
// ("materials/wood/floorb"): build/textures/maps/<map>/wood/floorb_n.png and _r.png,
// made on the player's machine (tools/tex_normals.py), loaded as the characters' are
// (bl_load_normal_map); nil without one. The reflections use them for the surfaces'
// facing and roughness (variant surface). BL_PBR=0: none.
static int env_pbr = 1;
static float env_pbr_bump = 1;  // BL_PBR_BUMP: how much the maps' bumps shade the light (0 none)
static float env_pbr_spec = 1.5f;  // BL_PBR_SPEC: how much the lights shine on them (0 none)
static float env_pom_depth = 0.015f, env_pom_dist = 1500;  // BL_POM_DEPTH, BL_POM_DIST
// With the surface depth, how much darker the walls' mortar and other low parts are in any
// light (as rock's crevices, material_rock).
static float env_ssdm_cavity = 0.35f;  // BL_SSDM_CAVITY

// PBRify maps by surface (materials/ left off): where each is, those loaded (while in use),
// and those loaded ahead (pbr_prefetch) until first asked for, with the ones being loaded.
// A surface's height map for the parallax (<name>_h.png beside its <name>_n.png, from
// tools/tex_height.py) goes in the same tables under "<name>#h".
static NSMutableDictionary<NSString *, NSString *> *pbr_paths;
// How metallic Chord found each surface it made maps for (tools/tex_chord.py's
// chord_metal.txt), by the same names.
static NSMutableDictionary<NSString *, NSNumber *> *chord_metal;
static void pbr_paths_load(void);

// How metallic a material is, by its name: the metal folder, and chrome or steel
// anywhere (models' parts). In the metal folder, what Chord found when it made the
// surface's maps (painted metal is not metallic); elsewhere its guess is left out, as it
// finds a little metal in plaster and stone.
static float material_metal(const char *name)
{
    if (!name) return 0;
    if (strstr(name, "chrome") || strstr(name, "steel")) return 1;
    if (strncmp(name, "materials/metal/", 16)) return 0;
    pbr_paths_load();
    NSNumber *m = chord_metal[@(name + 10)];
    return m ? m.floatValue : 0.8f;
}
static NSMapTable<NSString *, id<MTLTexture>> *pbr_loaded;
static NSMutableDictionary<NSString *, id<MTLTexture>> *pbr_ready;
static NSMutableDictionary<NSString *, NSNumber *> *pbr_ready_at;  // when each was loaded ahead
static NSMutableSet<NSString *> *pbr_loading;
static os_unfair_lock pbr_lock = OS_UNFAIR_LOCK_INIT;

static void pbr_paths_load(void)
{
    if (pbr_paths) return;
    pbr_paths = [NSMutableDictionary dictionary];
    pbr_loaded = [NSMapTable strongToWeakObjectsMapTable];
    pbr_ready = [NSMutableDictionary dictionary], pbr_loading = [NSMutableSet set];
    pbr_ready_at = [NSMutableDictionary dictionary];
    char exe[1024];
    uint32_t n = sizeof exe;
    if (!_NSGetExecutablePath(exe, &n) && strrchr(exe, '/')) {
        *strrchr(exe, '/') = 0;  // build/tests
        NSString *root = [[@(exe) stringByAppendingPathComponent:@"../textures/maps"] stringByStandardizingPath];
        for (NSString *map in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
            NSString *dir = [root stringByAppendingPathComponent:map];
            for (NSString *rel in [NSFileManager.defaultManager enumeratorAtPath:dir])
                if ([rel hasSuffix:@"_n.png"])
                    pbr_paths[[rel substringToIndex:rel.length - 6]] = [dir stringByAppendingPathComponent:rel];
        }
        // Height maps: those beside the normal maps found.
        unsigned long heights = 0;
        for (NSString *key in pbr_paths.allKeys) {
            NSString *h = [[pbr_paths[key] substringToIndex:pbr_paths[key].length - 6] stringByAppendingString:@"_h.png"];
            if ([NSFileManager.defaultManager fileExistsAtPath:h]) pbr_paths[[key stringByAppendingString:@"#h"]] = h, heights++;
        }
        fprintf(stderr, "[metal] PBRify maps: %lu surfaces (%lu with height) in %s\n", (unsigned long)pbr_paths.count - heights,
                heights, root.UTF8String);
        chord_metal = [NSMutableDictionary dictionary];
        NSString *list = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"chord_metal.txt"]
                                                   encoding:NSUTF8StringEncoding error:nil];
        for (NSString *line in [list componentsSeparatedByString:@"\n"]) {
            NSArray<NSString *> *f = [line componentsSeparatedByString:@" "];
            if (f.count == 2) chord_metal[f[0]] = @(f[1].floatValue);
        }
        if (chord_metal.count)
            fprintf(stderr, "[metal] Chord maps: %lu surfaces' metalness\n", (unsigned long)chord_metal.count);
    }
}

static id<MTLTexture> pbr_load(id<MTLDevice> dev, NSString *key, NSString *path)
{
    return [key hasSuffix:@"#h"] ? bl_load_height_map(dev, path.UTF8String) : bl_load_normal_map(dev, path.UTF8String);
}

// The map `suffix` ("" the normal map, "#h" the height map) of the texture `name`.
static id<MTLTexture> pbr_map_of(const char *name, NSString *suffix)
{
    if (!env_pbr || !name || strncmp(name, "materials/", 10)) return nil;
    pbr_paths_load();
    NSString *key = [@(name + 10) stringByAppendingString:suffix];
    NSString *path = pbr_paths[key];
    if (!path) return nil;
    for (;;) {
        os_unfair_lock_lock(&pbr_lock);
        id<MTLTexture> t = [pbr_loaded objectForKey:key];
        if (!t && (t = pbr_ready[key]))
            [pbr_loaded setObject:t forKey:key], [pbr_ready removeObjectForKey:key], [pbr_ready_at removeObjectForKey:key];
        int busy = !t && [pbr_loading containsObject:key];
        os_unfair_lock_unlock(&pbr_lock);
        if (t) return t;
        if (!busy) break;
        usleep(200);
    }
    id<MTLTexture> t = pbr_load(mtl, key, path);
    os_unfair_lock_lock(&pbr_lock);
    if (t) [pbr_loaded setObject:t forKey:key];
    os_unfair_lock_unlock(&pbr_lock);
    return t;
}
static id<MTLTexture> pbr_map(const char *name) { return pbr_map_of(name, @""); }

// Starts loading the PBRify maps of a texture the game just filled, on another thread.
static void pbr_prefetch(uint32_t w, uint32_t h, uint32_t format, const uint8_t *data, uint32_t pitch)
{
    if (!env_pbr) return;
    pbr_paths_load();
    if (!pbr_paths.count) return;
    id<MTLDevice> dev = mtl;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const char *name = bl_tex_name_any_thread(w, h, format, data, pitch);
        if (!name || strncmp(name, "materials/", 10)) return;
        for (NSString *suffix in @[@"", @"#h"]) {
            NSString *key = [@(name + 10) stringByAppendingString:suffix], *path = pbr_paths[key];
            if (!path) continue;
            os_unfair_lock_lock(&pbr_lock);
            int skip = [pbr_loaded objectForKey:key] || pbr_ready[key] || [pbr_loading containsObject:key];
            if (!skip) [pbr_loading addObject:key];
            os_unfair_lock_unlock(&pbr_lock);
            if (skip) continue;
            id<MTLTexture> t = pbr_load(dev, key, path);
            os_unfair_lock_lock(&pbr_lock);
            [pbr_loading removeObject:key];
            double now = CFAbsoluteTimeGetCurrent();
            for (NSString *k in pbr_ready_at.allKeys)  // loaded ahead for a texture the game never drew
                if (now - pbr_ready_at[k].doubleValue > 120) [pbr_ready removeObjectForKey:k], [pbr_ready_at removeObjectForKey:k];
            if (t) pbr_ready[key] = t, pbr_ready_at[key] = @(now);
            os_unfair_lock_unlock(&pbr_lock);
        }
    });
}

// Textures given up by rewrites (texture_of), with the frame they were given up in, taken
// again for a texture of the same kind once the GPU is surely done with them: a texture
// the game rewrites every frame cycles through a few instead of a new one each time.
#define SPARE_MAX 256
// What a spare must match, read from it once when it is given up rather than from every
// spare at each take.
struct spare_kind {
    NSUInteger w, h, d, mips;
    MTLTextureType type;
    MTLPixelFormat pf;
    MTLTextureUsage usage;
    MTLStorageMode storage;
    MTLTextureSwizzleChannels swz;
};
static struct spare { void *t; unsigned long frame; struct spare_kind kind; } spare[SPARE_MAX];
static int nspare;

static id<MTLTexture> spare_take(MTLTextureDescriptor *d)
{
    struct spare_kind k;
    memset(&k, 0, sizeof k);
    k.w = d.width, k.h = d.height, k.d = d.depth, k.mips = d.mipmapLevelCount, k.type = d.textureType;
    k.pf = d.pixelFormat, k.usage = d.usage, k.storage = d.storageMode, k.swz = d.swizzle;
    for (int i = 0; i < nspare; i++) {
        if (frames - spare[i].frame <= FRAMES_IN_FLIGHT || memcmp(&spare[i].kind, &k, sizeof k)) continue;
        void *p = spare[i].t;
        spare[i] = spare[--nspare];
        return (__bridge_transfer id<MTLTexture>)p;
    }
    return [mtl newTextureWithDescriptor:d];
}

// Takes over the reference `t`; the oldest spare goes when there are too many.
static void spare_give(void *t)
{
    if (nspare == SPARE_MAX) {
        int o = 0;
        for (int i = 1; i < nspare; i++)
            if (spare[i].frame < spare[o].frame) o = i;
        CFRelease(spare[o].t);
        spare[o] = spare[--nspare];
    }
    id<MTLTexture> x = (__bridge id<MTLTexture>)t;
    struct spare *e = &spare[nspare++];
    memset(&e->kind, 0, sizeof e->kind);
    e->kind.w = x.width, e->kind.h = x.height, e->kind.d = x.depth, e->kind.mips = x.mipmapLevelCount;
    e->kind.type = x.textureType, e->kind.pf = x.pixelFormat, e->kind.usage = x.usage, e->kind.storage = x.storageMode;
    e->kind.swz = x.swizzle;
    e->t = t, e->frame = frames;
}

// The Metal texture of a D3D texture object, created and refreshed from guest memory.
enum { REWRITES_QUICK = 3, REWRITE_GAP = 8, REWRITE_REST = 600 };
static id<MTLTexture> texture_of(struct obj *tex)
{
    if (tex->type == OBJ_SURFACE) return target_texture(tex);
    int rt = (tex->usage & 1) != 0;  // D3DUSAGE_RENDERTARGET
    id<MTLTexture> t = (__bridge id<MTLTexture>)tex->gpu;
    struct texfmt tf = texture_format(tex->format);
    if (!t) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = tex->type == OBJ_CUBETEXTURE ? MTLTextureTypeCube
                      : tex->type == OBJ_VOLUMETEXTURE ? MTLTextureType3D : MTLTextureType2D;
        d.pixelFormat = rt ? target_format(tex->format) : tf.pf;
        d.width = tex->width, d.height = tex->height, d.depth = tex->type == OBJ_VOLUMETEXTURE ? tex->depth : 1;
        tex->gpu_scale = 1;
        if (rt && tex == shadow_atlas) {
            tex->gpu_scale = shadow_res_wanted();
            d.width *= (NSUInteger)tex->gpu_scale, d.height *= (NSUInteger)tex->gpu_scale;
            d.pixelFormat = shadow_format_wanted();
        }
        d.mipmapLevelCount = tex->levels;
        d.usage = MTLTextureUsageShaderRead | (rt ? MTLTextureUsageRenderTarget : 0);
        d.storageMode = rt ? MTLStorageModePrivate : MTLStorageModeShared;
        if (!rt) d.swizzle = tf.swz;
        t = [mtl newTextureWithDescriptor:d];
        if (!t) bl_fatal("cannot create a %ux%u texture of format %u", tex->width, tex->height, tex->format);
        tex->gpu = (__bridge_retained void *)t;
        tex->dirty = !rt;
        tex->blank = rt;
        if (!rt)
            for (uint32_t i = 0; i < tex->nsubs; i++) tex->subs[i]->dirty = 1;
    }
    int top = tex->dirty && !rt && tex->subs[0]->dirty;  // its first level rewritten, not only smaller ones
    if (tex->dirty && !rt && tex->used) {
        // Rewritten after draws used it, which may still be encoded in this frame or running
        // on the GPU: those keep the old texture (it waits among the spares) and the new
        // contents go to another. The main menu's particle systems share a few textures
        // and rewrite them between draws within a frame; uploading in place showed every
        // system the last image written.
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = t.textureType, d.pixelFormat = t.pixelFormat;
        d.width = t.width, d.height = t.height, d.depth = t.depth, d.mipmapLevelCount = t.mipmapLevelCount;
        d.usage = t.usage, d.storageMode = t.storageMode, d.swizzle = t.swizzle;
        id<MTLTexture> n = spare_take(d);
        if (n) {
            spare_give(tex->gpu);
            tex->gpu = (__bridge_retained void *)n;
            t = n;
            for (uint32_t i = 0; i < tex->nsubs; i++) tex->subs[i]->dirty = 1;
        }
    }
    if (tex->dirty && !rt) {
        uint32_t faces = tex->type == OBJ_CUBETEXTURE ? 6 : 1;
        uint64_t tu = hitch_now();
        for (uint32_t f = 0; f < faces; f++)
            for (uint32_t l = 0; l < tex->levels; l++) {
                struct obj *s = tex->subs[f * tex->levels + l];
                if (s->dirty) upload_level(t, tf, s, f, l);
            }
        hitch_upload_ns += hitch_now() - tu;
        tex->dirty = 0;
        // Some textures the game rewrites every few frames without D3DUSAGE_DYNAMIC (images it
        // draws into on the CPU). After REWRITES_QUICK top-level rewrites each within
        // REWRITE_GAP frames of the last, one is taken as dynamic: what it holds is no longer
        // looked for among the files (hashing all of it each time cost the most of a frame's
        // texture work), and what an earlier fill found is let go, as it shows that no more.
        // Left alone for REWRITE_REST frames it is a still picture again (below).
        if (top && tex->type == OBJ_TEXTURE && tex->quick < REWRITES_QUICK) {
            if (tex->top_frame && frames - tex->top_frame <= REWRITE_GAP) tex->quick++;
            if (tex->quick == REWRITES_QUICK) {
                if (tex->hires) CFRelease(tex->hires), tex->hires = NULL;
                if (tex->pbr) CFRelease(tex->pbr), tex->pbr = NULL;
                if (tex->pom) CFRelease(tex->pom), tex->pom = NULL;
                tex->gloss = tex->metal = 0, tex->wet = tex->rock = tex->faces = 0;
                tex->rain = 0;
            }
        }
        if (top) tex->top_frame = frames;
    }
    // Several rewrites in the few frames of a level's load make a still picture look
    // rewritten as it goes: once it has rested, what it holds is looked for again.
    if (!rt && tex->quick >= REWRITES_QUICK && frames - tex->top_frame >= REWRITE_REST) tex->quick = 0, top = 1;
    if (top) {
        int dyn = (tex->usage & 0x200) || tex->quick >= REWRITES_QUICK;
        // An upscaled texture for what the game put in the top level (not for textures it
        // rewrites as it goes).
        uint64_t t0 = hitch_now();
        if (top && tex->type == OBJ_TEXTURE && !dyn && !env_upscale_off) {
            if (tex->hires) CFRelease(tex->hires);
            id<MTLTexture> h = bl_hires_texture(mtl, tex->width, tex->height, tex->format, bl_g2h(tex->subs[0]->mem),
                                                tex->subs[0]->pitch, tex->serial, tex->fills);
            tex->hires = h ? (__bridge_retained void *)h : NULL;
        }
        if (top && tex->type == OBJ_TEXTURE && !dyn) {
            const char *name = bl_tex_name(tex->width, tex->height, tex->format, bl_g2h(tex->subs[0]->mem),
                                           tex->subs[0]->pitch);
            tex->tex_name = name, tex->glow_gen = -1;
            tex->gloss = material_gloss(name);
            tex->metal = material_metal(name);
            tex->wet = material_wet(name);
            tex->rock = material_rock(name);
            tex->faces = prop_remodel_face_material(name);
            wet_rain_sheet(tex);
            if (tex->pbr) CFRelease(tex->pbr);
            uint64_t t1 = hitch_now();
            id<MTLTexture> m = pbr_map(name);
            hitch_pbr_ns += hitch_now() - t1;
            tex->pbr = m ? (__bridge_retained void *)m : NULL;
            if (tex->pom) CFRelease(tex->pom);
            id<MTLTexture> hm = m && env_pom_depth > 0 ? pbr_map_of(name, @"#h") : nil;
            tex->pom = hm ? (__bridge_retained void *)hm : NULL;
        }
        hitch_tex_ns += hitch_now() - t0;
    }
    tex->used = 1;
    return tex->hires ? (__bridge id<MTLTexture>)tex->hires : t;
}

// The world view's size for a back buffer `full`: world_res of the resolution, but no
// smaller than the scaler can bring up to `full` (MetalFX's most, 3 times for FSR 4 and MTSR, like
// its Ultra Performance), the whole of `full` if that is not smaller. Returns 1 if smaller.
static int world_size(id<MTLTexture> full, NSUInteger *w, NSUInteger *h)
{
    static float metalfx_max;
    if (!metalfx_max) metalfx_max = [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:mtl];
    double most = upscaler == UPSCALER_FSR4 || upscaler == UPSCALER_MTSR ? 3.0 : metalfx_max > 1 ? metalfx_max : 1;
    uint32_t vw = view_w ? view_w : resized_w, vh = view_h ? view_h : resized_h;
    *w = (NSUInteger)lround(vw * world_res), *h = (NSUInteger)lround(vh * world_res);
    NSUInteger lw = (NSUInteger)ceil(full.width / most), lh = (NSUInteger)ceil(full.height / most);
    if (*w < lw || *h < lh) *w = lw, *h = lh;
    if (vw && vh && *w < full.width && *h < full.height && *w && *h) return 1;
    *w = full.width, *h = full.height;
    return 0;
}

// The world view's own smaller texture standing for the back buffer or its depth buffer
// (`full`) while it is drawn (world_low).
static id<MTLTexture> world_texture(struct obj *o, id<MTLTexture> full)
{
    id<MTLTexture> __strong *t = o == world_bb ? &world_color : &world_depth;
    NSUInteger w, h;
    world_size(full, &w, &h);
    if (!*t || (*t).width != w || (*t).height != h || (*t).pixelFormat != full.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:full.pixelFormat width:w
                                                                                     height:h mipmapped:NO];
        td.usage = full.usage;
        td.storageMode = MTLStorageModePrivate;
        *t = [mtl newTextureWithDescriptor:td];
        (*t).label = o == world_bb ? @"world view" : @"world view depth";
        if (o == world_bb) world_color_blank = 1;
        fprintf(stderr, "[metal] upscaling: the world view at %lux%lu, the window %lux%lu\n", (unsigned long)w,
                 (unsigned long)h, (unsigned long)full.width, (unsigned long)full.height);
    }
    return *t;
}

// Render target surfaces: their own texture, or a level of the texture they belong to;
// the back buffer and its depth buffer the world view's smaller ones while it is drawn.
static id<MTLTexture> target_texture(struct obj *o)
{
    id<MTLTexture> t = target_full(o);
    return world_low && (o == world_bb || o == world_ds) ? world_texture(o, t) : t;
}

static id<MTLTexture> target_full(struct obj *o)
{
    if (o->gpu) return (__bridge id<MTLTexture>)o->gpu;
    id<MTLTexture> t;
    struct obj *owner = o->owner;
    if (owner && owner->type != OBJ_DEVICE && (owner->usage & 1)) {
        id<MTLTexture> parent = texture_of(owner);
        uint32_t i = 0;
        while (i < owner->nsubs && owner->subs[i] != o) i++;
        NSUInteger level = i % owner->levels, slice = i / owner->levels;
        t = [parent newTextureViewWithPixelFormat:parent.pixelFormat textureType:MTLTextureType2D
                                           levels:NSMakeRange(level, 1) slices:NSMakeRange(slice, 1)];
        o->gpu_scale = owner->gpu_scale;
    } else {
        // The device's own colour surfaces (the back buffer) keep 16-bit floats with deep
        // colour, so the game's many blended passes (lightmaps, fog, decals) do not band,
        // and the world view keeps the light past white (its overbright lightmaps, glows
        // added on glows) for the bloom and the tone map at the end of post_apply. What
        // else is drawn there clamps to 0..1 like the 8-bit format it stands for (setup_draw,
        // d3d_ps_params out_max); reads and copies to 8-bit surfaces convert (as_bgra8,
        // d3d_render_stretch).
        MTLPixelFormat pf = target_format(o->format);
        if (deep_color && pf == MTLPixelFormatBGRA8Unorm && owner && owner->type == OBJ_DEVICE)
            pf = MTLPixelFormatRGBA16Float;
        NSUInteger w = o->width * obj_scale(o), h = o->height * obj_scale(o);
        if (view_w && (o == out_bb || o == out_ds)) w = view_w, h = view_h;  // a resolution changed live
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h
                                                                                 mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:d];
        o->blank = 1;
    }
    t.label = [NSString stringWithFormat:@"surface %ux%u fmt %u", o->width, o->height, o->format];
    o->gpu = (__bridge_retained void *)t;
    return t;
}

// --- shaders -----------------------------------------------------------------------

// One D3DVERTEXELEMENT9.
struct element { uint16_t stream, offset; uint8_t type, method, usage, index; };

@interface BLShader : NSObject {
@public
    struct d3d_shader_info info;
    const uint32_t *code;  // NULL for fixed-function stages: ff (pixel) or ffv (vertex)
    struct d3d_ff_ps ff;
    struct d3d_ff_vs ffv;
    int ff_vertex;
    uint64_t serial;
    NSMutableDictionary<NSData *, id> *variants;  // id<MTLFunction>, or NSNull for a shader that failed
    NSMutableSet<NSData *> *building;              // variants compiling in the background (builds_background)
    uint32_t size;                                 // its bytecode's length
    // Background compile of the likely variant, started when the game creates the
    // shader (d3d_render_shader_created); shader_function waits for it.
    dispatch_group_t early;
    struct d3d_shader_variant early_variant;
    id early_function;  // id<MTLFunction> or NSNull, written by the background block
    _Atomic int early_state;  // 0 queued, 1 compiling in the background, 2 taken by a draw
    // For lightmap_for: pixel, the coordinate t<n> each of stages 0-7 reads as it is (-1
    // none); vertex, what each oT<n> is made from (d3d_shader_sample_coord, _lightmap_coord).
    int8_t lm_reg[8];
    int lm_known;
    // The last variants shader_function answered, so most draws skip the look-up in
    // `variants` (which holds them; nothing is taken out of it).
    struct d3d_shader_variant recent_v[2];
    __unsafe_unretained id recent_f[2];
    int nrecent;
}
@end
@implementation BLShader
@end

static uint64_t next_serial = 1;

static BLShader *shader_of(struct obj *o)
{
    if (o->gpu) return (__bridge BLShader *)o->gpu;
    BLShader *sh = [BLShader new];
    char err[256];
    sh->code = bl_g2h(o->mem);
    sh->size = o->size;
    if (d3d_shader_parse(sh->code, &sh->info, err, sizeof err)) bl_fatal("shader: %s", err);
    sh->serial = next_serial++;
    sh->variants = [NSMutableDictionary new];
    o->gpu = (__bridge_retained void *)sh;
    return sh;
}

// The pixel "shader" of a draw without one: the texture stage cascade, one BLShader per
// distinct set of stage states.
static BLShader *ff_pixel_shader(struct d3d_state *s)
{
    static NSMutableDictionary<NSData *, BLShader *> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    struct d3d_ff_ps k;
    memset(&k, 0, sizeof k);
    for (int i = 0; i < 8; i++) {
        const uint32_t *t = s->tss[i];
        k.colorop[i] = (uint8_t)t[1];
        if (k.colorop[i] <= 1) break;
        k.colorarg[i][0] = (uint8_t)t[26], k.colorarg[i][1] = (uint8_t)t[2], k.colorarg[i][2] = (uint8_t)t[3];
        k.alphaop[i] = (uint8_t)t[4];
        k.alphaarg[i][0] = (uint8_t)t[27], k.alphaarg[i][1] = (uint8_t)t[5], k.alphaarg[i][2] = (uint8_t)t[6];
        k.resultarg[i] = (uint8_t)t[28], k.texcoord[i] = (uint8_t)(t[11] & 7);
    }
    k.specular = s->rs[29] != 0;  // SPECULARENABLE
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    BLShader *sh = cache[key];
    if (sh) return sh;
    sh = [BLShader new];
    sh->ff = k;
    sh->info.pixel = 1, sh->info.major = 1;  // ps_1_x rules for projected texcoords
    sh->info.color_outputs = 1;
    sh->info.sampler_mask = d3d_ff_ps_samplers(&k);
    sh->serial = next_serial++;
    sh->variants = [NSMutableDictionary new];
    cache[key] = sh;
    if (getenv("BL_FF_TRACE")) {
        fprintf(stderr, "[ff] pixel stages %lu:", (unsigned long)sh->serial);
        for (int i = 0; i < 8 && k.colorop[i] > 1; i++)
            fprintf(stderr, " [%d: color %u(%#x,%#x,%#x) alpha %u(%#x,%#x,%#x) tc %u%s]", i, k.colorop[i],
                    k.colorarg[i][1], k.colorarg[i][2], k.colorarg[i][0], k.alphaop[i], k.alphaarg[i][1],
                    k.alphaarg[i][2], k.alphaarg[i][0], k.texcoord[i], k.resultarg[i] == 5 ? " temp" : "");
        fprintf(stderr, "%s\n", k.specular ? " +specular" : "");
    }
    return sh;
}

// The vertex "shader" of a draw without one, for the inputs its declaration has.
static BLShader *ff_vertex_shader(const struct element *el, int nel)
{
    static NSMutableDictionary<NSData *, BLShader *> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    struct d3d_ff_vs k;
    memset(&k, 0, sizeof k);
    for (int j = 0; j < nel; j++) {
        if (el[j].usage == 9 && el[j].index == 0) k.positiont = 1;  // POSITIONT
        if (el[j].usage == 10 && el[j].index < 2) k.color[el[j].index] = 1;
        if (el[j].usage == 5 && el[j].index < 8) k.tex_mask |= (uint8_t)(1u << el[j].index);
    }
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    BLShader *sh = cache[key];
    if (sh) return sh;
    sh = [BLShader new];
    sh->ffv = k, sh->ff_vertex = 1;
    sh->info.input_mask = 1, sh->info.input_usage[0] = k.positiont ? 9 : 0;
    for (int c = 0; c < 2; c++)
        if (k.color[c]) sh->info.input_mask |= 2u << c, sh->info.input_usage[1 + c] = 10, sh->info.input_index[1 + c] = (uint8_t)c;
    for (int n = 0; n < 8; n++)
        if (k.tex_mask & (1u << n))
            sh->info.input_mask |= 8u << n, sh->info.input_usage[3 + n] = 5, sh->info.input_index[3 + n] = (uint8_t)n;
    sh->serial = next_serial++;
    sh->variants = [NSMutableDictionary new];
    cache[key] = sh;
    return sh;
}

// Row-major 4x4 product a * b (D3D matrices are row-major, vectors are rows).
static void mat_mul(const float *a, const float *b, float *out)
{
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) {
            float t = 0;
            for (int k = 0; k < 4; k++) t += a[4 * i + k] * b[4 * k + j];
            out[4 * i + j] = t;
        }
}

// BL_SHADER_STATS=1: time spent building shaders and pipelines during draws, per frame.
static int env_shader_stats;
static uint64_t build_ns[2], build_count[2], frame_build_ns;  // [0] shaders, [1] pipelines
static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// A tessellated vertex shader's pre-pass (d3d9_shader.c), on its main function; and the
// pre-pass's pipeline, on the main pipeline.
static char tess_pre_key;

// Translates and compiles one variant: an MTLFunction, or NSNull (logged) when the
// shader does not translate or compile. Thread-safe; `code` is the shader's bytecode
// (NULL for the fixed-function stages in sh).
static id compile_variant(BLShader *sh, const uint32_t *code, const struct d3d_shader_variant *v)
{
    char err[256];
    char *msl = code ? d3d_shader_msl(code, v, err, sizeof err)
                : sh->ff_vertex ? d3d_ff_vs_msl(&sh->ffv, err, sizeof err) : d3d_ff_ps_msl(&sh->ff, v, err, sizeof err);
    if (!msl) {
        fprintf(stderr, "[metal] shader %lu does not translate: %s\n", (unsigned long)sh->serial, err);
        return [NSNull null];
    }
    NSError *error = nil;
    MTLCompileOptions *opt = [MTLCompileOptions new];
    opt.mathMode = MTLMathModeSafe;
    NSString *source = [NSString stringWithUTF8String:msl];
    // BL_SHADER_SALT=x changes every source, so macOS's own shader cache misses: a
    // first launch, for measuring.
    if (getenv("BL_SHADER_SALT")) source = [NSString stringWithFormat:@"// %s\n%@", getenv("BL_SHADER_SALT"), source];
    id<MTLLibrary> lib = [mtl newLibraryWithSource:source options:opt error:&error];
    if (!lib) {
        fprintf(stderr, "[metal] shader %lu does not compile, its draws are skipped: %s\n%s\n",
                (unsigned long)sh->serial, error.localizedDescription.UTF8String, msl);
        free(msl);
        return [NSNull null];
    }
    free(msl);
    id<MTLFunction> f = [lib newFunctionWithName:@"bl_main"], pre = [lib newFunctionWithName:@"bl_pre"];
    if (pre) objc_setAssociatedObject(f, &tess_pre_key, pre, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return f;
}

// Switching an effect in the options (bl_effect_set) gives the world's draws other shader
// variants and pipelines (reflection info, albedo, surface targets), all needed on the
// next frame. Built there one after another, that frame stopped for half a minute when
// macOS's shader cache had none of them. So from then on, until a frame of the world view
// is drawn with nothing missing, a missing variant or pipeline is built in the background
// on all cores, and the draws that need it are left out until it is ready (the next
// frames; under the options screen, which covers the world). builds_finish takes up the
// finished ones between frames.
static int builds_background;
static unsigned long frame_waiting;  // draws left out this frame for a build in the background
static unsigned long builds_running, builds_done[2];
static os_unfair_lock built_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSArray *> *built;  // {shader, variant, function} or {key, pipeline}, under built_lock
static NSMutableSet<NSData *> *pipelines_building, *pipelines_failed;  // failed: logged once, not tried again

static void build_queue(void (^block)(void))
{
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    builds_running++;
    dispatch_async(queue, block);
}

static void build_done(NSArray *b)
{
    os_unfair_lock_lock(&built_lock);
    if (!built) built = [NSMutableArray new];
    [built addObject:b];
    os_unfair_lock_unlock(&built_lock);
}

// A shader that does not translate or compile is logged once and its draws are
// skipped (NSNull in the cache), so one bad shader does not end the game.
static id<MTLFunction> shader_function(BLShader *sh, const struct d3d_shader_variant *v)
{
    for (int i = 0; i < sh->nrecent; i++)
        if (!memcmp(&sh->recent_v[i], v, sizeof *v)) return sh->recent_f[i] == [NSNull null] ? nil : sh->recent_f[i];
    NSData *key = [NSData dataWithBytes:v length:sizeof *v];
    id f = sh->variants[key];
    if (f) {
        sh->recent_v[1] = sh->recent_v[0], sh->recent_f[1] = sh->recent_f[0];
        sh->recent_v[0] = *v, sh->recent_f[0] = f;
        if (sh->nrecent < 2) sh->nrecent++;
        return f == [NSNull null] ? nil : f;
    }
    if (builds_background && !sh->early) {
        if (!sh->building) sh->building = [NSMutableSet new];
        if (![sh->building containsObject:key]) {
            [sh->building addObject:key];
            // The game may release the shader before the compile ends: compile from a copy.
            NSData *code = sh->code ? [NSData dataWithBytes:sh->code length:sh->size] : nil;
            struct d3d_shader_variant cv = *v;
            build_queue(^{
              id fn = compile_variant(sh, code ? code.bytes : NULL, &cv);
              build_done(@[ sh, key, fn ]);
            });
        }
        frame_waiting++;
        return nil;
    }
    uint64_t t0 = now_ns();
    if (sh->early) {
        // Still queued behind other shaders: compile it here instead of waiting. Already
        // compiling: wait for it.
        int queued = 0;
        if (!atomic_compare_exchange_strong(&sh->early_state, &queued, 2)) {
            dispatch_group_wait(sh->early, DISPATCH_TIME_FOREVER);
            sh->variants[[NSData dataWithBytes:&sh->early_variant length:sizeof sh->early_variant]] = sh->early_function;
        }
        sh->early = nil, sh->early_function = nil;
        f = sh->variants[key];
    }
    if (!f) {
        f = compile_variant(sh, sh->code, v);
        sh->variants[key] = f;
        build_count[0]++;
    }
    uint64_t dt = now_ns() - t0;  // with an early compile: only the part not yet done
    build_ns[0] += dt, frame_build_ns += dt;
    return f == [NSNull null] ? nil : f;
}

// Compiling a shader the first time a draw uses it stalls that frame: about 30 ms per
// shader when macOS's shader cache does not have it yet (first launch, or after a
// macOS update), and over half a second on a map's first frame. The game creates its
// shaders while loading, so each one starts compiling then, on all cores, for the
// variant its draws most likely use: float vertex inputs, 2D textures, no projected
// texture coordinates. A draw that needs another variant compiles it as before.
// BL_SHADER_EARLY=0 turns this off.
static int env_shader_early;
static unsigned long shaders_early;
static void ensure_device(void);

void d3d_render_shader_created(struct obj *o)
{
    ensure_device();
    if (!env_shader_early) return;
    BLShader *sh = shader_of(o);
    struct d3d_shader_variant v;
    memset(&v, 0, sizeof v);
    if (sh->info.pixel)
        for (uint32_t i = 0; i < D3D_SHADER_MAX_SAMPLERS; i++)
            if (sh->info.sampler_mask & (1u << i))
                v.tex_kind[i] = (uint8_t)(sh->info.sampler_type[i] ? sh->info.sampler_type[i] : D3D_TEX_2D);
    // With reflections on, the world's shaders draw with reflection info (setup_draw).
    effect_settings();
    if (sh->info.pixel && (ssr_on() || env_sss) && !(sh->info.color_outputs & 2)) v.reflection_info = 1;
    if (sh->info.pixel && env_ssil && !(sh->info.color_outputs & 4)) v.albedo = 1;
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    // The game may release the shader before the compile ends: compile from a copy.
    NSData *code = [NSData dataWithBytes:sh->code length:o->size];
    sh->early = dispatch_group_create();
    sh->early_variant = v;
    shaders_early++;
    dispatch_group_async(sh->early, queue, ^{
      int queued = 0;
      if (atomic_compare_exchange_strong(&sh->early_state, &queued, 1))
          sh->early_function = compile_variant(sh, code.bytes, &v);
    });
}

// Internal shaders: partial clears.
static id<MTLRenderPipelineState> clear_pipeline(MTLPixelFormat color, MTLPixelFormat depth, uint32_t mask, int info);
static id<MTLRenderPipelineState> stretch_pipeline(MTLPixelFormat color, int blend);

// --- vertex input --------------------------------------------------------------------

// D3DDECLTYPE -> Metal vertex format and the shader-side type.
static MTLVertexFormat decl_format(uint32_t type, uint8_t *kind)
{
    *kind = D3D_IN_FLOAT;
    switch (type) {
    case 0: return MTLVertexFormatFloat;
    case 1: return MTLVertexFormatFloat2;
    case 2: return MTLVertexFormatFloat3;
    case 3: return MTLVertexFormatFloat4;
    case 4: return MTLVertexFormatUChar4Normalized_BGRA;  // D3DCOLOR
    case 5: *kind = D3D_IN_UINT; return MTLVertexFormatUChar4;
    case 6: *kind = D3D_IN_SINT; return MTLVertexFormatShort2;
    case 7: *kind = D3D_IN_SINT; return MTLVertexFormatShort4;
    case 8: return MTLVertexFormatUChar4Normalized;
    case 9: return MTLVertexFormatShort2Normalized;
    case 10: return MTLVertexFormatShort4Normalized;
    case 11: return MTLVertexFormatUShort2Normalized;
    case 12: return MTLVertexFormatUShort4Normalized;
    case 14: return MTLVertexFormatInt1010102Normalized;
    case 15: return MTLVertexFormatHalf2;
    case 16: return MTLVertexFormatHalf4;
    default: LOG_ONCE("[metal] vertex type %u not supported\n", type); return MTLVertexFormatFloat4;
    }
}


// Elements of the bound declaration, or of the FVF expressed as a declaration.
static int vertex_elements(struct d3d_state *s, struct element *e, int max)
{
    int n = 0;
    if (s->vdecl) {
        const struct element *d = bl_g2h(s->vdecl->mem);
        while (n < max && d[n].stream != 0xFF) e[n] = d[n], n++;
        return n;
    }
    uint32_t fvf = s->fvf;
    uint16_t off = 0;
#define ADD(t, u, i, size) (e[n++] = (struct element){0, off, t, 0, u, i}, off += size)
    uint32_t pos = fvf & 0x400E;
    if (pos == 0x4) ADD(3, 9, 0, 16);       // XYZRHW: POSITIONT
    else if (pos) {
        ADD(2, 0, 0, 12);                   // XYZ
        int weights = pos == 0x6 ? 1 : pos == 0x8 ? 2 : pos == 0xA ? 3 : pos == 0xC ? 4 : pos == 0xE ? 5 : 0;
        if (pos == 0x4002) ADD(3, 0, 1, 4); // XYZW: w joins the position (approximation)
        if (weights) {
            int last_is_index = (fvf & 0x1000) || (fvf & 0x8000);  // LASTBETA_UBYTE4 / D3DCOLOR
            int w = weights - (last_is_index ? 1 : 0);
            if (w) ADD((uint8_t)(w - 1), 1, 0, (uint16_t)(4 * w));
            if (last_is_index) ADD((fvf & 0x1000) ? 5 : 4, 2, 0, 4);
        }
    }
    if (fvf & 0x10) ADD(2, 3, 0, 12);       // NORMAL
    if (fvf & 0x20) ADD(0, 4, 0, 4);        // PSIZE
    if (fvf & 0x40) ADD(4, 10, 0, 4);       // DIFFUSE
    if (fvf & 0x80) ADD(4, 10, 1, 4);       // SPECULAR
    uint32_t ntex = (fvf >> 8) & 15;
    for (uint32_t i = 0; i < ntex && n < max; i++) {
        uint32_t f = (fvf >> (16 + 2 * i)) & 3;  // 0: 2 floats, 1: 3, 2: 4, 3: 1
        static const uint8_t type[4] = {1, 2, 3, 0}, size[4] = {8, 12, 16, 4};
        ADD(type[f], 5, (uint8_t)i, size[f]);
    }
#undef ADD
    return n;
}

// --- pipeline state --------------------------------------------------------------------

struct pipe_key {
    uint64_t vs, ps;
    struct d3d_shader_variant vsv, psv;
    uint16_t color_format, depth_format;
    uint32_t blend[7];  // enable, src, dst, op, src alpha, dst alpha, op alpha
    uint32_t write_mask;
    struct { uint16_t offset; uint8_t format, buffer; } attr[16];
    uint16_t stride[17];
    uint8_t constant[17];
    uint8_t point;
    uint8_t info;    // reflection info attachment: 0 none, 1 kept, 2 written
    uint8_t albedo;  // the surfaces' colour attachment (albedo_texture), the same; 3 blended in by a decal
    uint8_t surface; // the surfaces' facing and roughness attachment (surface_texture), the same
    uint8_t disp;    // how far they stand out (disp_texture), the same; 3 blended away by a see-through draw
    uint8_t reactive;  // FSR 3's reactive mask (reactive_texture): 0 none, 1 kept, 2 written, 3 the most kept
};

static NSMutableDictionary<NSData *, id<MTLRenderPipelineState>> *pipelines;
static NSMutableDictionary<NSData *, id<MTLDepthStencilState>> *depth_states;
static NSMutableDictionary<NSData *, id<MTLSamplerState>> *samplers;
static id<MTLBuffer> zero_buffer;

static MTLBlendFactor blend_factor(uint32_t b, int alpha)
{
    switch (b) {
    case 1: return MTLBlendFactorZero;
    case 2: return MTLBlendFactorOne;
    case 3: return alpha ? MTLBlendFactorSourceAlpha : MTLBlendFactorSourceColor;
    case 4: return alpha ? MTLBlendFactorOneMinusSourceAlpha : MTLBlendFactorOneMinusSourceColor;
    case 5: return MTLBlendFactorSourceAlpha;
    case 6: return MTLBlendFactorOneMinusSourceAlpha;
    case 7: return MTLBlendFactorDestinationAlpha;
    case 8: return MTLBlendFactorOneMinusDestinationAlpha;
    case 9: return alpha ? MTLBlendFactorDestinationAlpha : MTLBlendFactorDestinationColor;
    case 10: return alpha ? MTLBlendFactorOneMinusDestinationAlpha : MTLBlendFactorOneMinusDestinationColor;
    case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 14: return alpha ? MTLBlendFactorBlendAlpha : MTLBlendFactorBlendColor;
    case 15: return alpha ? MTLBlendFactorOneMinusBlendAlpha : MTLBlendFactorOneMinusBlendColor;
    default: return MTLBlendFactorOne;
    }
}

static MTLBlendOperation blend_op(uint32_t op)
{
    switch (op) {
    case 2: return MTLBlendOperationSubtract;
    case 3: return MTLBlendOperationReverseSubtract;
    case 4: return MTLBlendOperationMin;
    case 5: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}

static MTLCompareFunction compare(uint32_t f)
{
    static const MTLCompareFunction m[] = {
        MTLCompareFunctionAlways, MTLCompareFunctionNever, MTLCompareFunctionLess, MTLCompareFunctionEqual,
        MTLCompareFunctionLessEqual, MTLCompareFunctionGreater, MTLCompareFunctionNotEqual,
        MTLCompareFunctionGreaterEqual, MTLCompareFunctionAlways,
    };
    return f <= 8 ? m[f] : MTLCompareFunctionAlways;
}

static MTLStencilOperation stencil_op(uint32_t op)
{
    static const MTLStencilOperation m[] = {
        MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationZero, MTLStencilOperationReplace,
        MTLStencilOperationIncrementClamp, MTLStencilOperationDecrementClamp, MTLStencilOperationInvert,
        MTLStencilOperationIncrementWrap, MTLStencilOperationDecrementWrap,
    };
    return op <= 8 ? m[op] : MTLStencilOperationKeep;
}

// The draw's vertex inputs as the key has them.
static MTLVertexDescriptor *vertex_descriptor(const struct pipe_key *k)
{
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    uint32_t used = 0;
    for (int i = 0; i < 16; i++) {
        if (!k->attr[i].format) continue;
        vd.attributes[i].format = (MTLVertexFormat)k->attr[i].format;
        vd.attributes[i].offset = k->attr[i].offset;
        vd.attributes[i].bufferIndex = k->attr[i].buffer;
        used |= 1u << k->attr[i].buffer;
    }
    for (int b = 0; b < 17; b++) {
        if (!(used & (1u << b))) continue;
        if (k->constant[b] || !k->stride[b]) {
            vd.layouts[b].stepFunction = MTLVertexStepFunctionConstant;
            vd.layouts[b].stepRate = 0;
            vd.layouts[b].stride = k->stride[b] ? k->stride[b] : 16;
        } else {
            vd.layouts[b].stride = k->stride[b];
        }
    }
    return vd;
}

// The pipeline (and a tessellated draw's pre-pass on it), or nil (logged). Thread-safe.
static id<MTLRenderPipelineState> pipeline_build(MTLRenderPipelineDescriptor *d, id<MTLFunction> pre,
                                                 MTLVertexDescriptor *vd)
{
    NSError *error = nil;
    id<MTLRenderPipelineState> p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) {
        fprintf(stderr, "[metal] pipeline failed, its draws are skipped: %s\n", error.localizedDescription.UTF8String);
        return nil;
    }
    if (pre) {
        MTLRenderPipelineDescriptor *dp = [d copy];
        dp.vertexFunction = pre, dp.fragmentFunction = nil, dp.vertexDescriptor = vd, dp.rasterizationEnabled = NO;
        id<MTLRenderPipelineState> pp = [mtl newRenderPipelineStateWithDescriptor:dp error:&error];
        if (!pp) {
            fprintf(stderr, "[metal] pipeline failed, its draws are skipped: %s\n", error.localizedDescription.UTF8String);
            return nil;
        }
        objc_setAssociatedObject(p, &tess_pre_key, pp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return p;
}

// In front of `pipelines`, for the look-up every draw makes: keys hashed and compared in
// place, with no NSData made. Like `pipelines`, nothing is taken out; once three quarters
// full, new pipelines are only in `pipelines`.
enum { PIPE_RECENT = 4096 };
static struct pipe_recent { uint64_t h; struct pipe_key *k; void *p; } pipe_recent[PIPE_RECENT];
static int npipe_recent;

static uint64_t bytes_hash(const void *d, size_t n)
{
    const uint8_t *b = d;
    uint64_t h = 0xcbf29ce484222325ull, w;
    for (; n >= 8; b += 8, n -= 8) memcpy(&w, b, 8), h = (h ^ w) * 0x100000001b3ull, h ^= h >> 29;
    for (; n; b++, n--) h = (h ^ *b) * 0x100000001b3ull;
    return h ^ h >> 32;
}

static id<MTLRenderPipelineState> pipeline_cached(const struct pipe_key *k, uint64_t h)
{
    for (uint32_t i = (uint32_t)h & (PIPE_RECENT - 1);; i = (i + 1) & (PIPE_RECENT - 1)) {
        const struct pipe_recent *r = &pipe_recent[i];
        if (!r->k) return nil;
        if (r->h == h && !memcmp(r->k, k, sizeof *k)) return (__bridge id<MTLRenderPipelineState>)r->p;
    }
}

static void pipeline_remember(const struct pipe_key *k, uint64_t h, id<MTLRenderPipelineState> p)
{
    if (npipe_recent >= PIPE_RECENT * 3 / 4) return;
    uint32_t i = (uint32_t)h & (PIPE_RECENT - 1);
    while (pipe_recent[i].k) i = (i + 1) & (PIPE_RECENT - 1);
    struct pipe_key *c = malloc(sizeof *c);
    if (!c) return;
    *c = *k;
    pipe_recent[i] = (struct pipe_recent){h, c, (__bridge_retained void *)p};
    npipe_recent++;
}

// Recent look-ups of a dictionary keyed by bytes, in front of it: a hit makes no NSData
// and asks no dictionary. One per dictionary, its keys all one length; direct-mapped by the
// key's hash. la_clear forgets them all, for a dictionary that has lost entries.
enum { LA_SLOTS = 2048 };
struct lookaside {
    uint32_t gen;
    struct la_slot { uint64_t h; uint32_t gen; void *key; void *val; } e[LA_SLOTS];
};

static int la_get(struct lookaside *la, const void *key, size_t len, void **val)
{
    uint64_t h = bytes_hash(key, len);
    const struct la_slot *e = &la->e[h & (LA_SLOTS - 1)];
    if (!e->key || e->gen != la->gen || e->h != h || memcmp(e->key, key, len)) return 0;
    *val = e->val;
    return 1;
}

static void la_put(struct lookaside *la, const void *key, size_t len, void *val)
{
    uint64_t h = bytes_hash(key, len);
    struct la_slot *e = &la->e[h & (LA_SLOTS - 1)];
    if (!e->key && !(e->key = malloc(len))) return;
    memcpy(e->key, key, len);
    e->h = h, e->gen = la->gen, e->val = val;
}

static void la_clear(struct lookaside *la) { la->gen++; }

static void pipeline_failed(NSData *key)
{
    if (!pipelines_failed) pipelines_failed = [NSMutableSet new];
    [pipelines_failed addObject:key];
}

static id<MTLRenderPipelineState> pipeline(struct pipe_key *k, id<MTLFunction> vs, id<MTLFunction> ps)
{
    uint64_t h = bytes_hash(k, sizeof *k);
    id<MTLRenderPipelineState> p = pipeline_cached(k, h);
    if (p) return p;
    NSData *key = [NSData dataWithBytes:k length:sizeof *k];
    p = pipelines[key];
    if (p) {
        pipeline_remember(k, h, p);
        return p;
    }
    if ([pipelines_failed containsObject:key]) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = ps;
    MTLVertexDescriptor *vd = vertex_descriptor(k);
    // Tessellated (draw_patches): the main function reads the pre-pass's results instead.
    id<MTLFunction> pre = k->vsv.tess ? objc_getAssociatedObject(vs, &tess_pre_key) : nil;
    d.vertexDescriptor = pre ? nil : vd;
    d.colorAttachments[0].pixelFormat = (MTLPixelFormat)k->color_format;
    if (k->color_format) {
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
        c.blendingEnabled = k->blend[0] != 0;
        c.sourceRGBBlendFactor = blend_factor(k->blend[1], 0);
        c.destinationRGBBlendFactor = blend_factor(k->blend[2], 0);
        c.rgbBlendOperation = blend_op(k->blend[3]);
        c.sourceAlphaBlendFactor = blend_factor(k->blend[4], 1);
        c.destinationAlphaBlendFactor = blend_factor(k->blend[5], 1);
        c.alphaBlendOperation = blend_op(k->blend[6]);
        MTLColorWriteMask m = 0;
        if (k->write_mask & 1) m |= MTLColorWriteMaskRed;
        if (k->write_mask & 2) m |= MTLColorWriteMaskGreen;
        if (k->write_mask & 4) m |= MTLColorWriteMaskBlue;
        if (k->write_mask & 8) m |= MTLColorWriteMaskAlpha;
        c.writeMask = m;
    }
    if (k->info) {
        d.colorAttachments[1].pixelFormat = INFO_FORMAT;
        d.colorAttachments[1].writeMask = k->info == 2 ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    }
    if (k->albedo) {
        d.colorAttachments[2].pixelFormat = ALBEDO_FORMAT;
        d.colorAttachments[2].writeMask = k->albedo >= 2 ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        if (k->albedo == 3) {  // a decal: its colour over the wall's by its alpha, the wall's mark kept
            MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[2];
            c.blendingEnabled = YES;
            c.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha, c.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            c.sourceAlphaBlendFactor = MTLBlendFactorZero, c.destinationAlphaBlendFactor = MTLBlendFactorOne;
        }
    }
    if (k->surface) {
        d.colorAttachments[3].pixelFormat = SURFACE_FORMAT;
        d.colorAttachments[3].writeMask = k->surface == 2 ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    }
    if (k->disp) {
        d.colorAttachments[4].pixelFormat = DISP_FORMAT;
        d.colorAttachments[4].writeMask = k->disp >= 2 ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        if (k->disp == 3) {  // a see-through draw: the height times one minus its alpha, the rest kept
            MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[4];
            c.blendingEnabled = YES;
            c.sourceRGBBlendFactor = MTLBlendFactorZero, c.destinationRGBBlendFactor = MTLBlendFactorOne;
            c.sourceAlphaBlendFactor = MTLBlendFactorZero, c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            c.rgbBlendOperation = c.alphaBlendOperation = MTLBlendOperationAdd;
        }
    }
    if (k->reactive) {
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[5];
        c.pixelFormat = REACTIVE_FORMAT;
        c.writeMask = k->reactive >= 2 ? MTLColorWriteMaskRed : MTLColorWriteMaskNone;
        if (k->reactive == 3) {  // a see-through draw: the most of its mark and what is there
            c.blendingEnabled = YES;
            c.sourceRGBBlendFactor = c.destinationRGBBlendFactor = MTLBlendFactorOne;
            c.sourceAlphaBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOne;
            c.rgbBlendOperation = c.alphaBlendOperation = MTLBlendOperationMax;
        }
    }
    d.depthAttachmentPixelFormat = (MTLPixelFormat)k->depth_format;
    d.stencilAttachmentPixelFormat = (MTLPixelFormat)k->depth_format;
    d.inputPrimitiveTopology = k->point ? MTLPrimitiveTopologyClassPoint : MTLPrimitiveTopologyClassUnspecified;
    if (builds_background) {
        if (!pipelines_building) pipelines_building = [NSMutableSet new];
        if (![pipelines_building containsObject:key]) {
            [pipelines_building addObject:key];
            build_queue(^{
              id<MTLRenderPipelineState> bp = pipeline_build(d, pre, vd);
              build_done(@[ key, bp ? (id)bp : [NSNull null] ]);
            });
        }
        frame_waiting++;
        return nil;
    }
    uint64_t t0 = now_ns();
    p = pipeline_build(d, pre, vd);
    uint64_t dt = now_ns() - t0;
    build_ns[1] += dt, build_count[1]++, frame_build_ns += dt;
    if (!p) {
        pipeline_failed(key);
        return nil;
    }
    pipelines[key] = p;
    pipeline_remember(k, h, p);
    return p;
}

// The finished background builds into the caches (between frames), and the background
// builds' end: a frame of the world view drawn with nothing missing.
static void builds_finish(void)
{
    os_unfair_lock_lock(&built_lock);
    NSArray<NSArray *> *done = built;
    built = nil;
    os_unfair_lock_unlock(&built_lock);
    for (NSArray *b in done) {
        builds_running--;
        if (b.count == 3) {
            BLShader *sh = b[0];
            sh->variants[b[1]] = b[2];
            [sh->building removeObject:b[1]];
            builds_done[0]++;
        } else {
            if (b[1] != [NSNull null]) pipelines[b[0]] = b[1];
            else pipeline_failed(b[0]);
            [pipelines_building removeObject:b[0]];
            builds_done[1]++;
        }
    }
    if (builds_background && !frame_waiting && !builds_running && frame_has_3d) {
        builds_background = 0;
        fprintf(stderr, "[metal] effects: %lu shaders and %lu pipelines built in the background\n", builds_done[0],
                builds_done[1]);
        builds_done[0] = builds_done[1] = 0;
    }
}

// Characters' and moving objects' own motion, for the temporal scaler. taa_motion's
// full-screen pass gives every pixel the camera's motion, which is wrong for what moves by
// itself: a character's bones change between frames, a door swings, a lift rises, and the
// scaler then throws its history away there or trails it behind (MetalFX blurs and ghosts,
// FSR 4 shows the world view's own pixels as steps). So each draw of the world view is
// noted with its constants (motion_note in setup_draw, motion_keep in render_draw); the
// same draw last frame (the same shader, vertices and indices, the nth such draw this
// frame) gives last frame's constants, bones and camera both. A skinned draw is always
// drawn again. Any other (rigid) only when it is solid (not blended, writing depth: a
// see-through beam or glow owns no depth to move) and its model matrix changed since the
// nearest of last frame's draws of the same model (motion_keep): the camera's motion is
// already right for what stands still, and the same props are drawn in another order as
// the view changes, so the nth draw of last frame can be another of them. taa_motion then draws
// them again over its pass (motion_run), the shader run on both sets of constants
// (d3d_shader_variant motion), where their depth matches what the frame drew.
@interface BLMotionDraw : NSObject {
  @public
    BLShader *vs;
    struct pipe_key key;  // its vertex inputs and the shader variant
    id<MTLBuffer> vb[17];
    NSUInteger vo[17];
    id<MTLBuffer> ib;
    NSUInteger io;
    MTLIndexType it;
    uint32_t ic;
    NSInteger bv;
    NSData *c, *cp;  // this frame's constants and last frame's
    struct d3d_vs_params vp;
    int rigid;  // not skinned: drawn again only when it moved (motion_keep)
    int32_t cap_off;  // its vertices' place in the characters' for the live lamps (lamp_caster_note), less its vertex ids
    uint32_t cap_ix;  // its indices' place in lamp_cap_ix
}
@end
@implementation BLMotionDraw
@end
static NSMutableArray<BLMotionDraw *> *motion_draws;
static NSMutableDictionary<NSData *, NSData *> *motion_seen, *motion_last;  // constants by draw, this frame and last
static NSMutableDictionary<NSData *, NSNumber *> *motion_count;              // this frame's draws by draw
// The rigid draws of each model, this frame and last: constants and model matrix in turn.
static NSMutableDictionary<NSData *, NSMutableArray<NSData *> *> *rigid_seen, *rigid_last;
static BLMotionDraw *motion_now;  // setup_draw's, for render_draw to finish or drop
static unsigned long motion_shown;

// Hair in two passes (env_hair_soft): first solid where its alpha is high, writing
// depth, then blended where it is lower (2 while setup_draw sets up that one), so its
// thin edges fade smoothly instead of being cut out.
static int hair_pass;

// The map's see-through lightmapped surfaces (a shore's sand laid over the beach) write no
// depth, so the occlusion and the other effects that read the depth saw what is under
// them and shaded them as that, a line along where they meet the opaque ground. In the
// world view each is drawn a second time for its depth alone, dithered by its alpha
// (variant dither), so a wave's edge fading in shades gradually rather than as a line
// (1 while setup_draw sets up that one).
static int overlay_depth;

static id<MTLDepthStencilState> depth_state(struct d3d_state *s, int has_depth)
{
    const uint32_t *rs = s->rs;
    uint32_t k[16] = {0};
    if (has_depth) {
        k[0] = rs[7] ? 1 : 0;           // ZENABLE
        k[1] = (rs[14] && hair_pass < 2) || overlay_depth;  // ZWRITEENABLE; not hair's blended passes
        k[2] = rs[23];                  // ZFUNC
        k[3] = rs[52];                  // STENCILENABLE
        if (k[3]) {
            k[4] = rs[53], k[5] = rs[54], k[6] = rs[55], k[7] = rs[56];  // FAIL, ZFAIL, PASS, FUNC
            k[8] = rs[58], k[9] = rs[59];                                // MASK, WRITEMASK
            k[10] = rs[185];                                             // TWOSIDEDSTENCILMODE
            if (k[10]) k[11] = rs[186], k[12] = rs[187], k[13] = rs[188], k[14] = rs[189];
        }
    }
    static struct lookaside la;
    void *known;
    if (la_get(&la, k, sizeof k, &known)) return (__bridge id<MTLDepthStencilState>)known;
    NSData *key = [NSData dataWithBytes:k length:sizeof k];
    id<MTLDepthStencilState> d = depth_states[key];
    if (d) {
        la_put(&la, k, sizeof k, (__bridge void *)d);
        return d;
    }
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = k[0] ? compare(k[2]) : MTLCompareFunctionAlways;
    dd.depthWriteEnabled = k[0] && k[1];
    if (k[3]) {
        MTLStencilDescriptor *front = [MTLStencilDescriptor new];
        front.stencilFailureOperation = stencil_op(k[4]);
        front.depthFailureOperation = stencil_op(k[5]);
        front.depthStencilPassOperation = stencil_op(k[6]);
        front.stencilCompareFunction = compare(k[7]);
        front.readMask = k[8] & 0xFF;
        front.writeMask = k[9] & 0xFF;
        dd.frontFaceStencil = front;
        if (k[10]) {
            MTLStencilDescriptor *back = [MTLStencilDescriptor new];
            back.stencilFailureOperation = stencil_op(k[11]);
            back.depthFailureOperation = stencil_op(k[12]);
            back.depthStencilPassOperation = stencil_op(k[13]);
            back.stencilCompareFunction = compare(k[14]);
            back.readMask = k[8] & 0xFF;
            back.writeMask = k[9] & 0xFF;
            dd.backFaceStencil = back;
        } else {
            dd.backFaceStencil = front;
        }
    }
    d = [mtl newDepthStencilStateWithDescriptor:dd];
    depth_states[key] = d;
    la_put(&la, k, sizeof k, (__bridge void *)d);
    return d;
}

static MTLSamplerAddressMode address_mode(uint32_t m)
{
    switch (m) {
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 3: return MTLSamplerAddressModeClampToEdge;
    case 4: return MTLSamplerAddressModeClampToBorderColor;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}

static id<MTLSamplerState> sampler_state(const uint32_t *ss, int mipmapped)
{
    uint32_t k[8] = {ss[1], ss[2], ss[3], ss[5], ss[6], mipmapped ? ss[7] : 0, ss[9], ss[10]};
    uint32_t border = ss[4];
    k[0] |= (border == 0xFFFFFFFFu ? 1u : border >> 24 ? 2u : 0u) << 8;  // border: opaque white/black or transparent
    static struct lookaside la;
    void *known;
    if (la_get(&la, k, sizeof k, &known)) return (__bridge id<MTLSamplerState>)known;
    NSData *key = [NSData dataWithBytes:k length:sizeof k];
    id<MTLSamplerState> st = samplers[key];
    if (st) {
        la_put(&la, k, sizeof k, (__bridge void *)st);
        return st;
    }
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.sAddressMode = address_mode(ss[1]);
    d.tAddressMode = address_mode(ss[2]);
    d.rAddressMode = address_mode(ss[3]);
    d.borderColor = border == 0xFFFFFFFFu ? MTLSamplerBorderColorOpaqueWhite
                  : border >> 24 ? MTLSamplerBorderColorOpaqueBlack : MTLSamplerBorderColorTransparentBlack;
    d.magFilter = ss[5] >= 2 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.minFilter = ss[6] >= 2 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.mipFilter = !mipmapped || ss[7] == 0 ? MTLSamplerMipFilterNotMipmapped
                : ss[7] == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
    d.lodMinClamp = ss[9];  // MAXMIPLEVEL: the largest level used
    if (ss[5] == 3 || ss[6] == 3) d.maxAnisotropy = ss[10] < 1 ? 1 : ss[10] > 16 ? 16 : ss[10];
    // The game asks for trilinear at most; filtered mipmapped textures also get
    // anisotropic filtering (BL_ANISO, default 16, 1 turns it off).
    if (d.minFilter == MTLSamplerMinMagFilterLinear && d.mipFilter != MTLSamplerMipFilterNotMipmapped &&
        env_aniso > d.maxAnisotropy)
        d.maxAnisotropy = env_aniso;
    d.supportArgumentBuffers = YES;  // for argument tables
    st = [mtl newSamplerStateWithDescriptor:d];
    samplers[key] = st;
    la_put(&la, k, sizeof k, (__bridge void *)st);
    return st;
}

// Placeholder for unbound samplers: D3D9 reads (0, 0, 0, 1).
static id<MTLTexture> dummy_texture(int kind)
{
    static id<MTLTexture> t[5];
    if (t[kind]) return t[kind];
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kind == D3D_TEX_CUBE ? MTLTextureTypeCube : kind == D3D_TEX_3D ? MTLTextureType3D : MTLTextureType2D;
    d.pixelFormat = MTLPixelFormatBGRA8Unorm;
    d.width = d.height = 1;
    d.storageMode = MTLStorageModeShared;
    t[kind] = [mtl newTextureWithDescriptor:d];
    uint32_t black = 0xFF000000u;
    for (NSUInteger slice = 0; slice < (kind == D3D_TEX_CUBE ? 6u : 1u); slice++)
        [t[kind] replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:slice withBytes:&black bytesPerRow:4
                 bytesPerImage:4];
    return t[kind];
}

static int tex_kind_of(struct obj *t)
{
    if (!t) return D3D_TEX_2D;
    return t->type == OBJ_CUBETEXTURE ? D3D_TEX_CUBE : t->type == OBJ_VOLUMETEXTURE ? D3D_TEX_3D : D3D_TEX_2D;
}

// --- passes ----------------------------------------------------------------------

static void ensure_device(void)
{
    if (mtl) return;
    // The Metal performance HUD (the options' box): Metal loads it only when MTL_HUD_ENABLED is
    // set as the device is made (the layer's developerHUDProperties alone shows nothing), so
    // the box takes effect at the next start.
    effect_settings();
    if (env_metal_hud && !getenv("MTL_HUD_ENABLED")) {
        setenv("MTL_HUD_ENABLED", "1", 1);
        fprintf(stderr, "[metal] Metal HUD on\n");
    }
    mtl = MTLCreateSystemDefaultDevice();
    if (!mtl) bl_fatal("no Metal device");
    if (![mtl supportsFamily:MTLGPUFamilyMetal4]) bl_fatal("this Mac's GPU does not support Metal 4");
    queue = [mtl newMTL4CommandQueue];
    cmd = [mtl newCommandBuffer];
    in_flight = dispatch_semaphore_create(FRAMES_IN_FLIGHT);
    for (int i = 0; i < FRAMES_IN_FLIGHT; i++) chunks[i] = [NSMutableArray new], allocators[i] = [mtl newCommandAllocator];
    mtl4_setup(mtl, queue, upload);
    dispatch_semaphore_wait(in_flight, DISPATCH_TIME_FOREVER);
    pipelines = [NSMutableDictionary new];
    depth_states = [NSMutableDictionary new];
    samplers = [NSMutableDictionary new];
    static const float zero[4] = {0, 0, 0, 0};
    zero_buffer = [mtl newBufferWithBytes:zero length:sizeof zero options:MTLResourceStorageModeShared];
    const char *m = getenv("BL_MAX_FRAMES");
    if (m) max_frames = atol(m);
    draw_stats = getenv("BL_DRAW_STATS") != NULL;
    draw_stats_frame = draw_stats ? atol(getenv("BL_DRAW_STATS")) : -1;
    if (draw_stats && strchr(getenv("BL_DRAW_STATS"), '+')) draw_stats_count = atol(strchr(getenv("BL_DRAW_STATS"), '+') + 1);
    env_draw_dump = getenv("BL_DRAW_DUMP");
    env_dump_dir = getenv("BL_DUMP_DIR");
    env_tex_stats = getenv("BL_TEX_STATS") != NULL;
    env_shadow_show = getenv("BL_SHADOW_SHOW") != NULL;
    fps_max = getenv("BL_FPS_MAX") ? atof(getenv("BL_FPS_MAX")) : 60;
    env_pacing = !(getenv("BL_PACING") && !strcmp(getenv("BL_PACING"), "0"));
    env_pacing_stats = getenv("BL_PACING_STATS") != NULL;
    env_hitch = getenv("BL_HITCH") ? atof(getenv("BL_HITCH")) : 1000;  // a frame over a second is always logged
    env_prefetch_off = getenv("BL_PREFETCH") && !atoi(getenv("BL_PREFETCH"));
    env_shader_stats = getenv("BL_SHADER_STATS") != NULL;
    env_shader_early = !(getenv("BL_SHADER_EARLY") && !strcmp(getenv("BL_SHADER_EARLY"), "0"));
    env_aniso = getenv("BL_ANISO") ? atoi(getenv("BL_ANISO")) : 16;
    env_aniso = env_aniso < 1 ? 1 : env_aniso > 16 ? 16 : env_aniso;
    deep_color = !(getenv("BL_DEEP_COLOR") && !strcmp(getenv("BL_DEEP_COLOR"), "0"));
    env_widescreen = !(getenv("BL_WIDESCREEN") && !strcmp(getenv("BL_WIDESCREEN"), "stretch"));
    effect_settings();
    env_ao_radius = getenv("BL_AO_RADIUS") ? (float)atof(getenv("BL_AO_RADIUS")) : 64;
    env_ao_strength = getenv("BL_AO_STRENGTH") ? (float)atof(getenv("BL_AO_STRENGTH")) : 1;
    env_ao_thickness = getenv("BL_AO_THICKNESS") ? (float)atof(getenv("BL_AO_THICKNESS")) : 16;
    env_ao_power = getenv("BL_AO_POWER") ? (float)atof(getenv("BL_AO_POWER")) : 2.2f;
    env_pbr = getenv("BL_PBR") ? atoi(getenv("BL_PBR")) != 0 : 1;
    env_pbr_spec = getenv("BL_PBR_SPEC") ? (float)atof(getenv("BL_PBR_SPEC")) : 1.5f;
    env_pbr_bump = getenv("BL_PBR_BUMP") ? (float)atof(getenv("BL_PBR_BUMP")) : 1;
    env_pom_depth = getenv("BL_POM_DEPTH") ? (float)atof(getenv("BL_POM_DEPTH")) : 0.015f;
    env_pom_dist = getenv("BL_POM_DIST") ? (float)atof(getenv("BL_POM_DIST")) : 1500;
    env_pom_rock = getenv("BL_POM_ROCK") ? (float)atof(getenv("BL_POM_ROCK")) : 2.5f;
    env_pom_ground = getenv("BL_POM_GROUND") ? (float)atof(getenv("BL_POM_GROUND")) : 2.0f;
    env_ssdm_cavity = getenv("BL_SSDM_CAVITY") ? (float)atof(getenv("BL_SSDM_CAVITY")) : 0.35f;
    env_ssr_strength = getenv("BL_SSR_STRENGTH") ? (float)atof(getenv("BL_SSR_STRENGTH")) : 1;
    env_ssr_fresnel = getenv("BL_SSR_FRESNEL") ? (float)atof(getenv("BL_SSR_FRESNEL")) : 3;
    env_ssr_blur = getenv("BL_SSR_BLUR") ? (float)atof(getenv("BL_SSR_BLUR")) : 0.02f;
    const char *tm = getenv("BL_TONEMAP");
    env_tonemap = !tm                   ? 0
                  : !strcmp(tm, "filmic")  ? 1
                  : !strcmp(tm, "filmicx") ? 2
                  : !strcmp(tm, "pbr")  ? 3
                  : !strcmp(tm, "pbrx") ? 4
                                        : 0;
    env_detail = !(getenv("BL_DETAIL") && !strcmp(getenv("BL_DETAIL"), "0"));
    if (getenv("BL_DETAIL_STRENGTH")) env_detail_strength = (float)atof(getenv("BL_DETAIL_STRENGTH"));
    if (getenv("BL_SHINE")) env_shine = (float)atof(getenv("BL_SHINE"));
    if (getenv("BL_CHARLIGHT")) env_charlight = (float)atof(getenv("BL_CHARLIGHT"));
    if (getenv("BL_CHARLIGHT_MIN")) env_charlight_min = (float)atof(getenv("BL_CHARLIGHT_MIN"));
    env_hair_u = getenv("BL_HAIR_U") && atoi(getenv("BL_HAIR_U"));
    if (getenv("BL_HAIR_FADE")) env_hair_fade = (float)atof(getenv("BL_HAIR_FADE"));
    if (getenv("BL_HAIR_SIM")) env_hair_sim = atoi(getenv("BL_HAIR_SIM"));
    if (getenv("BL_TESS")) env_tess = atoi(getenv("BL_TESS"));
    if (getenv("BL_TESS_ROUND")) env_tess_round = (float)atof(getenv("BL_TESS_ROUND"));
    if (getenv("BL_SHARPEN_STRENGTH")) env_sharpen_strength = (float)atof(getenv("BL_SHARPEN_STRENGTH"));
    if (getenv("BL_FSR4_SHARPNESS")) fsr4_sharpness = fminf(fmaxf((float)atof(getenv("BL_FSR4_SHARPNESS")), 0), 1);
    if (getenv("BL_SKIN_DETAIL_STRENGTH")) env_skin_detail_strength = (float)atof(getenv("BL_SKIN_DETAIL_STRENGTH"));
    if (getenv("BL_SKIN_DETAIL_SIZE")) env_skin_detail_size = (float)atof(getenv("BL_SKIN_DETAIL_SIZE"));
    if (getenv("BL_SKIN_DETAIL_BODY")) env_skin_detail_body = (float)atof(getenv("BL_SKIN_DETAIL_BODY"));
    env_cloth_detail = !(getenv("BL_CLOTH_DETAIL") && !strcmp(getenv("BL_CLOTH_DETAIL"), "0"));
    if (getenv("BL_CLOTH_DETAIL_STRENGTH")) env_cloth_detail_strength = (float)atof(getenv("BL_CLOTH_DETAIL_STRENGTH"));
    if (getenv("BL_CLOTH_DETAIL_SIZE")) env_cloth_detail_size = (float)atof(getenv("BL_CLOTH_DETAIL_SIZE"));
    if (getenv("BL_SKIN_DETAIL_MAX")) env_skin_detail_max = (float)atof(getenv("BL_SKIN_DETAIL_MAX"));
    if (getenv("BL_SKIN_DETAIL_MAX_BODY")) env_skin_detail_max_body = (float)atof(getenv("BL_SKIN_DETAIL_MAX_BODY"));
    if (getenv("BL_CLOTH_DETAIL_MAX")) env_cloth_detail_max = (float)atof(getenv("BL_CLOTH_DETAIL_MAX"));
    if (getenv("BL_PROP_TESS")) env_prop_tess = atoi(getenv("BL_PROP_TESS"));
    if (getenv("BL_LIGHTMAP_SMOOTH")) env_lightmap_smooth = atoi(getenv("BL_LIGHTMAP_SMOOTH"));
    if (getenv("BL_LIGHTMAP_SMOOTH_AT")) env_lightmap_at = atol(getenv("BL_LIGHTMAP_SMOOTH_AT"));
    if (getenv("BL_BLOOM_AT")) env_bloom_at = atol(getenv("BL_BLOOM_AT"));
    if (getenv("BL_SSIL_RADIUS")) env_ssil_radius = (float)atof(getenv("BL_SSIL_RADIUS"));
    if (getenv("BL_SSIL_STRENGTH")) env_ssil_strength = (float)atof(getenv("BL_SSIL_STRENGTH"));
    if (getenv("BL_SSIL_BLUR")) env_ssil_blur = atoi(getenv("BL_SSIL_BLUR"));
    if (getenv("BL_GI_STRENGTH")) env_gi_strength = (float)atof(getenv("BL_GI_STRENGTH"));
    if (getenv("BL_GI_AMBIENT")) env_gi_ambient = (float)atof(getenv("BL_GI_AMBIENT"));
    if (getenv("BL_GI_GLOW")) env_gi_glow = (float)atof(getenv("BL_GI_GLOW"));
    if (getenv("BL_BLOOM_STRENGTH")) env_bloom_strength = (float)atof(getenv("BL_BLOOM_STRENGTH"));
    if (getenv("BL_BLOOM_THRESHOLD")) env_bloom_threshold = (float)atof(getenv("BL_BLOOM_THRESHOLD"));
    if (getenv("BL_GLARE_STRENGTH")) env_glare_strength = (float)atof(getenv("BL_GLARE_STRENGTH"));
    if (getenv("BL_GLARE_THRESHOLD")) env_glare_threshold = (float)atof(getenv("BL_GLARE_THRESHOLD"));
    if (getenv("BL_EXPOSURE_RANGE")) sscanf(getenv("BL_EXPOSURE_RANGE"), "%f,%f", &env_exposure_lo, &env_exposure_hi);
    if (getenv("BL_HAIR_SOFT")) env_hair_soft = (float)atof(getenv("BL_HAIR_SOFT"));
    if (getenv("BL_HAIR_STRANDS")) env_hair_strands = (float)atof(getenv("BL_HAIR_STRANDS"));
    if (getenv("BL_HAIR_ROOT")) env_hair_root = (float)atof(getenv("BL_HAIR_ROOT"));
    if (getenv("BL_HAIR_GLOW")) env_hair_glow = (float)atof(getenv("BL_HAIR_GLOW"));
    if (getenv("BL_HAIR_MESH")) env_hair_mesh = atoi(getenv("BL_HAIR_MESH"));
    if (env_tess > 16) env_tess = 16;
    env_upscale_off = getenv("BL_UPSCALE") && !strcmp(getenv("BL_UPSCALE"), "0");
    upscaler_settings();
    env_remodel_off = getenv("BL_REMODEL") && !strcmp(getenv("BL_REMODEL"), "0");
    env_sss_eyes = !(getenv("BL_SSS_EYES") && !strcmp(getenv("BL_SSS_EYES"), "0"));
    env_tonemap_expand = getenv("BL_TONEMAP_EXPAND") ? (float)atof(getenv("BL_TONEMAP_EXPAND")) : 0.8f;
    env_hdr_peak = getenv("BL_HDR_PEAK") ? (float)atof(getenv("BL_HDR_PEAK")) : 4;
    env_hdr_headroom = getenv("BL_HDR_HEADROOM") ? (float)atof(getenv("BL_HDR_HEADROOM")) : 0;
    env_fog_density = getenv("BL_FOG_DENSITY") ? (float)atof(getenv("BL_FOG_DENSITY")) : 0.0002f;
    env_fog_dist = getenv("BL_FOG_DIST") ? (float)atof(getenv("BL_FOG_DIST")) : 2000;
    env_sss_width = getenv("BL_SSS_WIDTH") ? (float)atof(getenv("BL_SSS_WIDTH")) : 0.8f;
    env_sss_strength = getenv("BL_SSS_STRENGTH") ? (float)atof(getenv("BL_SSS_STRENGTH")) : 0.8f;
    env_sss_sheen = getenv("BL_SSS_SHEEN") ? (float)atof(getenv("BL_SSS_SHEEN")) : 3;
    env_sss_through = getenv("BL_SSS_THROUGH") ? (float)atof(getenv("BL_SSS_THROUGH")) : 1;
    shadow_settings();
}

// One Metal 4 command buffer, begun on the frame slot's allocator when first needed and
// committed at the end of the frame (or early, to read a target back). Each allocator is
// reset once the GPU has finished the frame that last used it (next_frame).
static int cmd_open;

static id<MTL4CommandBuffer> command_buffer(void)
{
    if (!cmd_open) [cmd beginCommandBufferWithAllocator:allocators[frame_slot]], cmd_open = 1;
    return cmd;
}

static void end_pass(void);

// Ends the open passes and commits (an empty command buffer if nothing was drawn, so
// the options' handlers still run).
static void commit(MTL4CommitOptions *options)
{
    end_pass();
    [command_buffer() endCommandBuffer];
    cmd_open = 0;
    mtl4_before_commit();
    id<MTL4CommandBuffer> list[1] = {cmd};
    if (options) [queue commit:list count:1 options:options];
    else [queue commit:list count:1];
}

// BL_GPU_STATS=2: GPU time per pass, summed by the function that began it, logged every
// 100 frames (GPU timestamps at the start and end of each pass; passes can overlap, so
// the parts may add up to more than the frame).
static int gpu_pass_stats = -1;
static id<MTL4CounterHeap> pass_heaps[FRAMES_IN_FLIGHT];
static const char *pass_names[FRAMES_IN_FLIGHT][512];
static int pass_count[FRAMES_IN_FLIGHT];
static double gpu_tick_ns = 1;  // ns per GPU timestamp tick

static int pass_stats_on(void)
{
    if (gpu_pass_stats < 0) {
        const char *e = getenv("BL_GPU_STATS");
        gpu_pass_stats = e && atoi(e) == 2;
        if (gpu_pass_stats) {
            MTL4CounterHeapDescriptor *d = [MTL4CounterHeapDescriptor new];
            d.type = MTL4CounterHeapTypeTimestamp, d.count = 2 * 512;
            for (int i = 0; i < FRAMES_IN_FLIGHT; i++) pass_heaps[i] = [mtl newCounterHeapWithDescriptor:d error:nil];
            gpu_tick_ns = 1e9 / (double)[mtl queryTimestampFrequency];
            fprintf(stderr, "[gpu] %.4f ns a timestamp tick\n", gpu_tick_ns);
        }
    }
    return gpu_pass_stats;
}

// The pass's pair of timestamps in this frame's heap (-1: none).
static NSInteger pass_stat(const char *name)
{
    if (!pass_stats_on() || pass_count[frame_slot] >= 512) return -1;
    int n = pass_count[frame_slot]++;
    pass_names[frame_slot][n] = name;
    return n;
}

static BLRender *stat_render(MTL4RenderPassDescriptor *d, const char *name)
{
    for (int i = 0; i < 8; i++) mtl4_track(d.colorAttachments[i].texture);  // 5: FSR 3's reactive mask
    mtl4_track(d.depthAttachment.texture), mtl4_track(d.stencilAttachment.texture);
    NSInteger n = pass_stat(name);
    return [[BLRender alloc] initWithEncoder:[command_buffer() renderCommandEncoderWithDescriptor:d]
                                        heap:pass_heaps[frame_slot] stat:n];
}

// A compute pass, also used for copies (Metal 4 has no blit passes).
static BLCompute *stat_compute(const char *name)
{
    NSInteger n = pass_stat(name);
    return [[BLCompute alloc] initWithEncoder:[command_buffer() computeCommandEncoder] heap:pass_heaps[frame_slot]
                                         stat:n];
}

// At the end of a frame's GPU work: its passes' times, added up by name.
static void pass_stats_done(int slot, unsigned long frame)
{
    static NSMutableDictionary<NSString *, NSNumber *> *sum;
    static int nframes;
    if (!sum) sum = [NSMutableDictionary dictionary];
    int n = pass_count[slot];
    NSData *r = n ? [pass_heaps[slot] resolveCounterRange:NSMakeRange(0, 2 * (NSUInteger)n)] : nil;
    const MTL4TimestampHeapEntry *t = r.bytes;
    // Passes overlap (one's vertex stage starts while the last one's fragments run), so
    // each is charged from the end of the one before it (or its own start, after a gap)
    // to its end: the parts add up to the frame.
    uint64_t prev_end = 0;
    double ms[512], total = 0;
    for (int i = 0; t && i < n; i++) {
        uint64_t lo = t[2 * i].timestamp, hi = t[2 * i + 1].timestamp;
        ms[i] = 0;
        if (!lo || hi <= lo) continue;
        if (prev_end > lo) lo = prev_end < hi ? prev_end : hi;
        prev_end = hi > prev_end ? hi : prev_end;
        ms[i] = (double)(hi - lo) * gpu_tick_ns / 1e6, total += ms[i];
        NSString *k = @(pass_names[slot][i]);
        sum[k] = @(sum[k].doubleValue + ms[i]);
    }
    // A frame over 100 ms on the GPU: its slowest passes at once (the system stops a
    // command buffer that runs for seconds, and that frame comes out black).
    if (total > 100) {
        fprintf(stderr, "[gpu] frame %lu took %.0f ms:", frame, total);
        for (int i = 0; i < n; i++)
            if (ms[i] > 5) fprintf(stderr, " %s(#%d) %.1f", pass_names[slot][i], i, ms[i]);
        fprintf(stderr, "\n");
    }
    if (++nframes == 100) {
        NSArray *keys = [sum keysSortedByValueUsingComparator:^(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
        fprintf(stderr, "[gpu] passes, ms a frame (to frame %lu):", frame);
        for (NSString *k in keys) fprintf(stderr, " %s %.2f", k.UTF8String, sum[k].doubleValue / 100);
        fprintf(stderr, "\n");
        [sum removeAllObjects], nframes = 0;
    }
}

static void end_pass(void)
{
    if (!enc) return;
    [enc endEncoding];
    enc = nil;
    enc_color = enc_depth = NULL;
}

// Opens a pass on the bound targets (render_target[0], depth_stencil), applying
// pending clears for them.
static void write_png(id<MTLBuffer> b, NSUInteger w, NSUInteger h, const char *path);
static id<MTLBuffer> read_target(id<MTLTexture> t);
static struct obj *last_offscreen_target;  // for BL_DUMP_FRAME: the last non-back-buffer color target

// Reflection info drawn by the world view's shaders (d3d_shader_variant reflection_info),
// the back buffer's size.
static unsigned long info_frame = ~0ul;  // the frame it was last drawn in
static id<MTLTexture> info_texture(id<MTLTexture> color)
{
    static id<MTLTexture> t;
    if (!t || t.width != color.width || t.height != color.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:INFO_FORMAT
                                                                                     width:color.width
                                                                                    height:color.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:td];
        t.label = @"reflection info";
    }
    return t;
}

// The surfaces' own colour (d3d_shader_variant albedo), drawn by the world view's shaders
// for the bounced light, the back buffer's size; alpha 0 where nothing was drawn.
static unsigned long albedo_frame = ~0ul;  // the frame it was last drawn in
static id<MTLTexture> albedo_texture(id<MTLTexture> color)
{
    static id<MTLTexture> t;
    if (!t || t.width != color.width || t.height != color.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:ALBEDO_FORMAT
                                                                                     width:color.width
                                                                                    height:color.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:td];
        t.label = @"surface colour";
    }
    return t;
}

// The surfaces' facing (view space) and roughness (-1 unknown) drawn by the world view's
// shaders (d3d_shader_variant surface) for the reflections, the back buffer's size; 0
// where nothing was drawn.
static unsigned long surface_frame = ~0ul;  // the frame it was last drawn in
static id<MTLTexture> surface_texture(id<MTLTexture> color)
{
    static id<MTLTexture> t;
    if (!t || t.width != color.width || t.height != color.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:SURFACE_FORMAT
                                                                                     width:color.width
                                                                                    height:color.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:td];
        t.label = @"surface facing";
    }
    return t;
}

// The surfaces' facing from their slope alone (d3d_shader_variant surface 2), for the surface
// depth's rounded edges (bevel_run); 0 where nothing was drawn.
static unsigned long disp_frame = ~0ul;  // the frame it was last drawn in
static id<MTLTexture> disp_texture(id<MTLTexture> color)
{
    static id<MTLTexture> t;
    if (!t || t.width != color.width || t.height != color.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:DISP_FORMAT
                                                                                     width:color.width
                                                                                    height:color.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:td];
        t.label = @"surface depth";
    }
    return t;
}

// FSR 3's reactive mask (Upscaler None, fsr3_native.inc): the world view's see-through
// draws (smoke, glows, glass; not decals) mark how much they changed a pixel, solid ones
// clear it (d3d_shader_variant reactive), so FSR 3 leans less on the history there and
// they do not smear. 0 where nothing see-through was drawn.
static unsigned long reactive_frame = ~0ul;  // the frame it was last drawn in
static id<MTLTexture> reactive_texture(id<MTLTexture> color)
{
    static id<MTLTexture> t;
    if (!t || t.width != color.width || t.height != color.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:REACTIVE_FORMAT
                                                                                     width:color.width
                                                                                    height:color.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:td];
        t.label = @"reactive mask";
    }
    return t;
}

static id<MTLTexture> hdr_world;
static unsigned long hdr_world_frame;  // the frame hdr_world was copied in
static unsigned long world_drawn_frame;  // the last frame a world view was finished in
static unsigned long world_keep;         // copied for the pause menu up to this frame (bl_metal_keep_world)

// The object whose `blank` stands for a colour target's texture: the surface's own, or the
// texture it is the only level and face of; NULL for a level of a bigger one.
static struct obj *blank_of(struct obj *o)
{
    struct obj *t = o->owner;
    if (!t || t->type == OBJ_DEVICE || !(t->usage & 1)) return o;
    return t->nsubs == 1 ? t : NULL;
}

static BLRender *pass(struct d3d_state *s)
{
    struct obj *color = s->render_target[0], *depth = s->depth_stencil;
    if (enc && enc_color == color && enc_depth == depth) return enc;
    end_pass();
    shadow_spot(s, 0);
    shadow_match_depth(color, depth);
    if (color && color != s->back_buffer) last_offscreen_target = color;
    MTL4RenderPassDescriptor *d = [MTL4RenderPassDescriptor new];
    if (color) {
        d.colorAttachments[0].texture = target_texture(color);
        d.colorAttachments[0].storeAction = MTLStoreActionStore;
        // A new target starts black and transparent, as Direct3D's do (Metal's hold whatever
        // the memory held): what the game never draws in it, like the water's refraction
        // above the waterline, reads as black. Only a target of one level and face: a pass
        // covers one.
        struct obj *b = blank_of(color);
        int blank = b && b->blank;
        if (b) b->blank = 0;
        // So does the world view's smaller picture when upscaling: what the game never draws
        // in it (its alpha) held whatever the memory held, often not a number.
        if (world_low && color == world_bb && world_color_blank) blank = 1, world_color_blank = 0;
        if (clear_color_target == color) {
            d.colorAttachments[0].loadAction = MTLLoadActionClear;
            d.colorAttachments[0].clearColor = clear_color;
            clear_color_target = NULL;
        } else if (blank) {
            d.colorAttachments[0].loadAction = MTLLoadActionClear;
            d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        } else {
            d.colorAttachments[0].loadAction = MTLLoadActionLoad;
        }
    }
    if (depth) {
        id<MTLTexture> t = target_texture(depth);
        // The world view's smaller depth buffer goes with its smaller picture only: another
        // target drawn with the depth buffer meanwhile gets the window-sized one.
        if (world_low && depth == world_ds && color != world_bb) t = target_full(depth);
        if (world_low && color == world_bb && depth != world_ds)
            bl_fatal("upscaling: the world view is drawn with a depth buffer of its own (%ux%u)", depth->width,
                     depth->height);
        d.depthAttachment.texture = t;
        d.stencilAttachment.texture = t;
        d.depthAttachment.storeAction = d.stencilAttachment.storeAction = MTLStoreActionStore;
        d.depthAttachment.loadAction = d.stencilAttachment.loadAction = MTLLoadActionLoad;
        if (clear_depth_target == depth) {
            if (clear_has_depth) {
                d.depthAttachment.loadAction = MTLLoadActionClear;
                d.depthAttachment.clearDepth = clear_depth;
            }
            if (clear_has_stencil) {
                d.stencilAttachment.loadAction = MTLLoadActionClear;
                d.stencilAttachment.clearStencil = clear_stencil;
            }
            clear_depth_target = NULL;
        }
    }
    // The world view's passes on the back buffer also draw reflection info (post_run),
    // cleared with the frame's first one or with the colour; with skin scattering it also
    // marks what characters drew (d3d_shader_variant skin).
    int info = (ssr_on() || env_sss || contact_on() || wet_on() || ssdm_on() || rc_on() || lamps_wanted()) &&
               color &&
               color == s->back_buffer && !menu_frame && view_state != 2;
    if (info) {
        id<MTLTexture> ct = target_texture(color);
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[1];
        a.texture = info_texture(ct);
        a.storeAction = MTLStoreActionStore;
        int fresh = info_frame != frames || d.colorAttachments[0].loadAction == MTLLoadActionClear;
        a.loadAction = fresh ? MTLLoadActionClear : MTLLoadActionLoad;
        a.clearColor = MTLClearColorMake(0, 0, 0, 0);
        info_frame = frames;
    }
    // And the surfaces' colour, for the bounced light, the contact shadows (which props
    // are), the light through thin parts of skin and the traced light, cleared the same way.
    int albedo = (env_ssil || env_gi || contact_on() || (env_sss && env_sss_through > 0 && pcss_on()) || rc_on() || lamps_wanted() ||
                  rtr_wanted()) &&
                 color && color == s->back_buffer && !menu_frame && view_state != 2;
    if (albedo) {
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[2];
        a.texture = albedo_texture(target_texture(color));
        a.storeAction = MTLStoreActionStore;
        int fresh = albedo_frame != frames || d.colorAttachments[0].loadAction == MTLLoadActionClear;
        a.loadAction = fresh ? MTLLoadActionClear : MTLLoadActionLoad;
        a.clearColor = MTLClearColorMake(0, 0, 0, 0);
        albedo_frame = frames;
    }
    // And the surfaces' facing and roughness, for the reflections and the traced light,
    // cleared the same way.
    int surface = info && (((ssr_on() || wet_on() || ssdm_on()) && env_pbr) || rc_on() || lamps_wanted());
    if (surface) {
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[3];
        a.texture = surface_texture(target_texture(color));
        a.storeAction = MTLStoreActionStore;
        int fresh = surface_frame != frames || d.colorAttachments[0].loadAction == MTLLoadActionClear;
        a.loadAction = fresh ? MTLLoadActionClear : MTLLoadActionLoad;
        a.clearColor = MTLClearColorMake(0, 0, 0, 0);
        surface_frame = frames;
    }
    // And their facing from their slope alone, for the rounded edges, cleared the same way.
    int disp = surface && ssdm_on();
    if (disp) {
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[4];
        a.texture = disp_texture(target_texture(color));
        a.storeAction = MTLStoreActionStore;
        int fresh = disp_frame != frames || d.colorAttachments[0].loadAction == MTLLoadActionClear;
        a.loadAction = fresh ? MTLLoadActionClear : MTLLoadActionLoad;
        a.clearColor = MTLClearColorMake(0, 0, 0, 0);
        disp_frame = frames;
    }
    // And the reactive mask, for FSR 3 with Upscaler None (its anti-aliasing) and for MTSR,
    // cleared the same way.
    int reactive = (upscaler == UPSCALER_NONE || upscaler == UPSCALER_MTSR) && color && color == s->back_buffer && !menu_frame && view_state != 2;
    if (reactive) {
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[5];
        a.texture = reactive_texture(target_texture(color));
        a.storeAction = MTLStoreActionStore;
        int fresh = reactive_frame != frames || d.colorAttachments[0].loadAction == MTLLoadActionClear;
        a.loadAction = fresh ? MTLLoadActionClear : MTLLoadActionLoad;
        a.clearColor = MTLClearColorMake(0, 0, 0, 0);
        reactive_frame = frames;
    }
    enc = stat_render(d, __func__);
    enc_color = color, enc_depth = depth, enc_info = info, enc_albedo = albedo, enc_surface = surface;
    enc_disp = disp, enc_reactive = reactive;
    int world_end = (post_result || ao_result || contact_result || pshadow_result) && color && color == s->back_buffer;
    if (post_result && color && color == s->back_buffer) post_apply(enc, target_texture(color), depth != NULL);
    if (ao_result && color && color == s->back_buffer) ao_apply(enc, target_texture(color), depth != NULL);
    if (contact_result && color && color == s->back_buffer)
        contact_apply(enc, target_texture(color), depth != NULL);
    if (pshadow_result && color && color == s->back_buffer)
        pshadow_apply(enc, target_texture(color), depth != NULL);
    if (dof_now && view_state == 2 && color && color == s->back_buffer && depth) {
        dof_now = 0;
        dof_run(target_texture(color), target_texture(depth), d);
    }
    // The world view with its effects drawn in, before the view model and HUD: through
    // the temporal scaler (and up to the window's size when upscaling).
    if ((taa_pending || world_low) && view_state == 2 && color && color == s->back_buffer) world_up(s, d);
    if (world_end) world_drawn_frame = frames;
    if (world_end && (rain_held.count || frames <= world_keep)) {
        // A copy of the finished world view, before the view model and HUD, for what reads
        // it: the pause menu, which shows it behind itself, and the rain drawn next.
        [enc endEncoding];
        id<MTLTexture> ct = target_texture(color);
        hdr_world = ao_texture(7, ct.pixelFormat, ct.width, ct.height);
        hdr_world_frame = frames;
        BLCompute *blit = stat_compute(__func__);
        [blit copyFromTexture:ct toTexture:hdr_world];
        [blit endEncoding];
        d.colorAttachments[0].loadAction = MTLLoadActionLoad;
        d.depthAttachment.loadAction = d.stencilAttachment.loadAction = MTLLoadActionLoad;
        if (info) d.colorAttachments[1].loadAction = MTLLoadActionLoad;
        enc = stat_render(d, __func__);
    }
    if (view_state == 2 && color && color == s->back_buffer) rain_draw_held();
    return enc;
}

// Runs a clear of the surface `o` still waiting for a pass, before it is read, copied
// to or replaced by a clear of another surface.
static void flush_clear_of(struct obj *o)
{
    if (!o || (o != clear_color_target && o != clear_depth_target)) return;
    struct d3d_state tmp;
    memset(&tmp, 0, sizeof tmp);
    if (o == clear_color_target) tmp.render_target[0] = o;
    if (o == clear_depth_target) {
        tmp.depth_stencil = o;
        // The world view's smaller depth buffer goes with its own picture (pass).
        if (world_low && o == world_ds) tmp.render_target[0] = world_bb;
    }
    // The whole target: an empty viewport would read as a part draw (shadow_spot).
    if (tmp.render_target[0]) tmp.viewport[2] = tmp.render_target[0]->width, tmp.viewport[3] = tmp.render_target[0]->height;
    end_pass();
    pass(&tmp);
    end_pass();
}

// Clears waiting on render targets a draw samples (as textures) run before it.
static void flush_sampled_clears(const struct d3d_state *s)
{
    if (!clear_color_target && !clear_depth_target) return;
    for (int i = 0; i < 20; i++) {
        struct obj *t = s->texture[i];
        if (t && (t->usage & 3) && t->nsubs)  // D3DUSAGE_RENDERTARGET, D3DUSAGE_DEPTHSTENCIL
            for (uint32_t j = 0; j < t->nsubs; j++) flush_clear_of(t->subs[j]);
    }
}

// Runs clears that no draw picked up.
static void flush_clears(struct d3d_state *s)
{
    if ((clear_color_target && clear_color_target == s->render_target[0]) ||
        (clear_depth_target && clear_depth_target == s->depth_stencil))
        pass(s);
    end_pass();
}

static NSMutableSet<NSNumber *> *dead_buffers;  // serials of buffers freed since the last swaps_forget

// The game destroyed `o`: what the caches remember of it goes (its serial is never used
// again, so nothing would find it; this frees the memory).
void d3d_render_forget(struct obj *o)
{
    if (o->type == OBJ_TEXTURE || o->type == OBJ_CUBETEXTURE)
        bl_detail_forget(o->serial, o->width, o->height);
    else if (o->type == OBJ_VERTEXBUFFER || o->type == OBJ_INDEXBUFFER) {
        if (!dead_buffers) dead_buffers = [NSMutableSet new];
        [dead_buffers addObject:@(o->serial)];
    }
}

static void lightmap_forget(struct obj *o);
void d3d_render_free(struct obj *o)
{
    if (o->hires) CFRelease(o->hires), o->hires = NULL;
    if (o->pbr) CFRelease(o->pbr), o->pbr = NULL;
    if (o->pom) CFRelease(o->pom), o->pom = NULL;
    if (o == world_bb) world_bb = NULL, world_low = 0;
    if (o == world_ds) world_ds = NULL, world_low = 0;
    lightmap_forget(o);
    // Before the early return: a surface cleared whole and freed before any pass has no
    // Metal texture yet, and the waiting clear must not keep its address.
    if (enc_color == o || enc_depth == o) end_pass();
    if (clear_color_target == o) clear_color_target = NULL;
    if (clear_depth_target == o) clear_depth_target = NULL;
    if (shadow_atlas == o) shadow_atlas = NULL;
    if (!o->gpu) return;
    id t = (__bridge_transfer id)o->gpu;  // released when t goes out of scope
    (void)t;
    o->gpu = NULL;
}

// Full screen when the game asks for it (no -window), unless BL_FULLSCREEN says otherwise.
static int game_windowed = 1;
static int full_screen(void)
{
    const char *f = getenv("BL_FULLSCREEN");
    return f && *f ? f[0] != '0' : !game_windowed;
}

// Display Mode, the Video tab's (bl_vgui.c): 0 windowed, 1 borderless, 2 full screen
// (bl_cocoa_set_display_mode), saved in the registry. Until the player picks one: full
// screen or a window as above.
#define DISPLAY_KEY_VALUE "DisplayMode"
int bl_display_mode_get(void)
{
    uint32_t v = bl_reg_get_dword(EFFECT_KEY, DISPLAY_KEY_VALUE, 3);
    return v <= 2 ? (int)v : full_screen() ? 2 : 0;
}

// The window changed mode by itself (bl_cocoa.m: the player's keys or the green button):
// saved without moving it again.
void bl_display_mode_note(int mode)
{
    if (mode < 0 || mode > 2 || (int)bl_reg_get_dword(EFFECT_KEY, DISPLAY_KEY_VALUE, 3) == mode) return;
    bl_reg_set_dword(EFFECT_KEY, DISPLAY_KEY_VALUE, (uint32_t)mode);
    fprintf(stderr, "[metal] display mode: %s (from the window)\n", mode == 2 ? "full screen" : "windowed");
}

void bl_display_mode_set(int mode)
{
    if (mode < 0 || mode > 2) return;
    bl_reg_set_dword(EFFECT_KEY, DISPLAY_KEY_VALUE, (uint32_t)mode);
    if (layer) bl_cocoa_set_display_mode(mode);
    fprintf(stderr, "[metal] display mode: %s\n", mode == 2 ? "full screen" : mode ? "borderless" : "windowed");
}

static uint32_t game_window;

// HDR: how far past normal white the screen goes now (BL_HDR_HEADROOM in its place), and
// the brightest the tone map takes the world view (post_apply), in the game's colours
// (sRGB carried on past 1): the headroom or BL_HDR_PEAK, whichever is less.
static float hdr_headroom(void)
{
    // asked of the screen once a frame: draws ask it too
    static float screen;
    static unsigned long asked = ~0ul;
    if (env_hdr_headroom > 0) return env_hdr_headroom;
    if (!layer) return 4;
    if (asked != frames) screen = bl_cocoa_edr_headroom(), asked = frames;
    return screen;
}

static float hdr_peak(void)
{
    float l = fmaxf(fminf(hdr_headroom(), env_hdr_peak), 1);
    return 1.055f * powf(l, 1 / 2.4f) - 0.055f;
}

// The window's pixels: sRGB, or with HDR (hdr_present) linear values, 1 at normal white
// and above it up to the screen's headroom. Switched when the HDR box changes.
static int layer_hdr = -1;
static void layer_format(void)
{
    if (!layer || layer_hdr == env_hdr) return;
    layer_hdr = env_hdr;
    // The game's colours are sRGB. Without a colour space the compositor shows them
    // unconverted, too saturated on a wide-gamut (P3) screen.
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(env_hdr ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceSRGB);
    layer.pixelFormat = env_hdr ? MTLPixelFormatRGBA16Float : deep_color ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm;
    layer.colorspace = cs;
    layer.wantsExtendedDynamicRangeContent = env_hdr != 0;
    CGColorSpaceRelease(cs);
}

void d3d_render_init(uint32_t window)
{
    ensure_device();
    game_window = window;
    if (getenv("BL_WINDOW")) {
        uint32_t w = resized_w ? resized_w : 1024, h = resized_h ? resized_h : 768;
        layer = bl_cocoa_open_window(w, h, "Vampire: The Masquerade – Bloodlines", window);
        if (layer) {
            layer.device = mtl;
            [queue addResidencySet:layer.residencySet];
            layer_format();
            layer.framebufferOnly = NO;
            layer.drawableSize = CGSizeMake(w, h);
            bl_cocoa_set_display_mode(bl_display_mode_get());
        }
    }
}

void d3d_render_windowed(int windowed)
{
    // Only a change of the game's setting moves the window; Cmd+Ctrl+F in between stays.
    if (windowed == game_windowed) return;
    game_windowed = windowed;
    if (layer) bl_cocoa_set_display_mode(bl_display_mode_get());
}

void d3d_render_resize(uint32_t width, uint32_t height)
{
    ensure_device();
    if (width != resized_w || height != resized_h)  // the game's own size changed
        view_w = view_h = view_next_w = view_next_h = 0;
    resized_w = width, resized_h = height;
    if (layer) {
        layer.drawableSize = CGSizeMake(width, height);
        bl_cocoa_set_content_size(width, height);
    }
}

// The Video tab's Apply with a new resolution (bl_vgui.c): 1 if it is drawn live from the
// next frame, 0 if it needs the game started again. Live are the sizes of the game's
// shape (within 1%): the back buffer, its depth and the window's picture become that size
// (out_apply); the game keeps its own size, which its menus and HUD are laid out for, and
// they are scaled to it. The game saves the size, so the next start is at it.
int bl_render_live_mode(uint32_t width, uint32_t height)
{
    if (!resized_w || !resized_h || !width || !height || width > 16384 || height > 16384) return 0;
    uint32_t cw, ch;
    bl_render_output_size(&cw, &ch);
    if (width == cw && height == ch) return 0;
    if (!bl_upscaler_fits(width, height)) return 0;  // the Video tab refuses it before (bl_vgui.c)
    if (fabs((double)width * resized_h - (double)height * resized_w) > 0.01 * (double)height * resized_w) return 0;
    view_next_w = width, view_next_h = height;
    return 1;
}

// The resolution drawn now (or from the next frame), for bl_vgui.c.
void bl_render_output_size(uint32_t *width, uint32_t *height)
{
    *width = view_next_w ? view_next_w : view_w ? view_w : resized_w;
    *height = view_next_h ? view_next_h : view_h ? view_h : resized_h;
}

static void fx_retire(id old);

// Between frames: a resolution from the Video tab. The back buffer and
// its depth get textures of that size when next drawn (target_full), the old ones held
// until no frame in flight uses them, and the window's picture is made that size.
static void out_apply(struct d3d_state *s)
{
    if (!view_next_w) return;
    int native = view_next_w == resized_w && view_next_h == resized_h;
    view_w = native ? 0 : view_next_w, view_h = native ? 0 : view_next_h;
    struct obj *own[2] = {s->back_buffer, s->auto_depth};
    for (int i = 0; i < 2; i++)
        if (own[i] && own[i]->gpu) {
            fx_retire((__bridge_transfer id)own[i]->gpu);
            own[i]->gpu = NULL;
        }
    out_bb = s->back_buffer, out_ds = s->auto_depth;
    if (layer) layer.drawableSize = CGSizeMake(view_next_w, view_next_h);
    fprintf(stderr, "[metal] resolution: %ux%u, drawn live (the game's own %ux%u)\n", view_next_w, view_next_h,
            resized_w, resized_h);
    view_next_w = view_next_h = 0;
}

// Viewport and scissor for the bound target.
static void set_viewport(struct d3d_state *s, BLRender *e, uint32_t tw, uint32_t th)
{
    const uint32_t *vp = s->viewport;
    static uint32_t full[6];
    static int force = -1;
    if (force < 0) force = getenv("BL_FORCE_VIEWPORT") != NULL;
    if (force) {  // debugging: draw everything to the whole target
        full[2] = tw, full[3] = th, full[4] = vp[4], full[5] = vp[5];
        vp = full;
    }
    int32_t x0 = (int32_t)vp[0], y0 = (int32_t)vp[1], x1 = x0 + (int32_t)vp[2], y1 = y0 + (int32_t)vp[3];
    if (s->rs[174]) {  // SCISSORTESTENABLE
        const int32_t *r = (const int32_t *)s->scissor;
        if (r[0] > x0) x0 = r[0];
        if (r[1] > y0) y0 = r[1];
        if (r[2] < x1) x1 = r[2];
        if (r[3] < y1) y1 = r[3];
    }
    // A target drawn at another size than the game made it (the shadow atlas larger, the
    // world view smaller when upscaling): the game's pixels taken to the texture's.
    const struct obj *rt = s->render_target[0];
    double sx = rt && rt->width ? (double)tw / rt->width : 1, sy = rt && rt->height ? (double)th / rt->height : 1;
    [e setViewport:(MTLViewport){vp[0] * sx, vp[1] * sy, vp[2] * sx, vp[3] * sy, u2f(vp[4]), u2f(vp[5])}];
    if (sx != 1 || sy != 1) {
        x0 = (int32_t)lround(x0 * sx), y0 = (int32_t)lround(y0 * sy), x1 = (int32_t)lround(x1 * sx),
        y1 = (int32_t)lround(y1 * sy);
    }
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > (int32_t)tw) x1 = (int32_t)tw;
    if (y1 > (int32_t)th) y1 = (int32_t)th;
    if (x1 <= x0 || y1 <= y0) x0 = y0 = 0, x1 = y1 = 0;
    [e setScissorRect:(MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)}];
}

void d3d_render_clear(struct d3d_state *s, uint32_t count, uint32_t rects, uint32_t flags, uint32_t color, float z,
                      uint32_t stencil)
{
    ensure_device();
    struct obj *rt = s->render_target[0], *ds = s->depth_stencil;
    if (!rt) return;
    shadow_spot(s, count > 0);
    if (draw_stats && (long)frames >= draw_stats_frame && (long)frames < draw_stats_frame + draw_stats_count)
        fprintf(stderr, "[clear] rt %ux%u count %u flags %#x color %#x vp %u,%u %ux%u\n", rt->width, rt->height, count, flags,
                color, s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
    // A depth clear after a view (a sky box drawn first) starts over: the occlusion is
    // for the view drawn after it.
    if ((flags & 2) && ds && view_state == 1) view_state = 0;
    if ((flags & 2) && ds && rt == s->back_buffer && view_state != 2) taa_forget_camera();
    const uint32_t *vp = s->viewport;
    int full = count == 0 && vp[0] == 0 && vp[1] == 0 && vp[2] >= rt->width && vp[3] >= rt->height &&
               (!s->rs[174] || (s->scissor[0] == 0 && s->scissor[1] == 0 && s->scissor[2] >= rt->width &&
                                s->scissor[3] >= rt->height));
    if (rt->owner && rt->owner == shadow_atlas && pcss_on()) color &= 0xFFFFFF;  // alpha: no caster (shadows)
    MTLClearColor cc = MTLClearColorMake((color >> 16 & 255) / 255.0, (color >> 8 & 255) / 255.0,
                                         (color & 255) / 255.0, (color >> 24) / 255.0);
    if (full) {
        end_pass();
        // A clear still waiting on another surface runs first, not lost.
        if ((flags & 1) && clear_color_target != rt) flush_clear_of(clear_color_target);
        if ((flags & 6) && ds && clear_depth_target != ds) flush_clear_of(clear_depth_target);
        if (flags & 1) clear_color_target = rt, clear_color = cc;  // D3DCLEAR_TARGET
        if ((flags & 6) && ds) {                                    // D3DCLEAR_ZBUFFER | D3DCLEAR_STENCIL
            if (clear_depth_target != ds) clear_has_depth = clear_has_stencil = 0;
            clear_depth_target = ds;
            if (flags & 2) clear_depth = z, clear_has_depth = 1;
            if (flags & 4) clear_stencil = stencil, clear_has_stencil = 1;
        }
        return;
    }
    // Partial clear: a quad per rectangle, inside the viewport.
    BLRender *e = pass(s);
    id<MTLTexture> t = target_texture(rt);
    MTLPixelFormat dfmt = ds ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
    uint32_t mask = (flags & 1 ? 1u : 0u) | (flags & 2 && ds ? 2u : 0u) | (flags & 4 && ds ? 4u : 0u);
    if (!mask) return;
    [e setRenderPipelineState:clear_pipeline(t.pixelFormat, dfmt, mask, enc_info | enc_albedo << 1 | enc_surface << 2 | enc_disp << 3 | enc_reactive << 4)];
    static NSMutableDictionary *clear_depth_states;
    if (!clear_depth_states) clear_depth_states = [NSMutableDictionary new];
    NSNumber *dk = @(mask);
    id<MTLDepthStencilState> dss = clear_depth_states[dk];
    if (!dss) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = (mask & 2) != 0;
        if (mask & 4) {
            MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
            sd.depthStencilPassOperation = MTLStencilOperationReplace;
            dd.frontFaceStencil = dd.backFaceStencil = sd;
        }
        dss = [mtl newDepthStencilStateWithDescriptor:dd];
        clear_depth_states[dk] = dss;
    }
    [e setDepthStencilState:dss];
    [e setStencilReferenceValue:stencil & 0xFF];
    [e setCullMode:MTLCullModeNone];
    [e setTriangleFillMode:MTLTriangleFillModeFill];
    [e setDepthBias:0 slopeScale:0 clamp:0];
    [e setViewport:(MTLViewport){0, 0, t.width, t.height, 0, 1}];
    float params[5] = {(float)cc.red, (float)cc.green, (float)cc.blue, (float)cc.alpha, z};
    [e setFragmentBytes:params length:sizeof params atIndex:0];
    [e setVertexBytes:params length:sizeof params atIndex:0];
    int32_t vx0 = (int32_t)vp[0], vy0 = (int32_t)vp[1], vx1 = vx0 + (int32_t)vp[2], vy1 = vy0 + (int32_t)vp[3];
    uint32_t n = count ? count : 1;
    for (uint32_t i = 0; i < n; i++) {
        int32_t x0 = vx0, y0 = vy0, x1 = vx1, y1 = vy1;
        if (count) {
            const int32_t *r = bl_g2h(rects + 16 * i);
            if (r[0] > x0) x0 = r[0];
            if (r[1] > y0) y0 = r[1];
            if (r[2] < x1) x1 = r[2];
            if (r[3] < y1) y1 = r[3];
        }
        if (s->rs[174]) {
            const int32_t *r = (const int32_t *)s->scissor;
            if (r[0] > x0) x0 = r[0];
            if (r[1] > y0) y0 = r[1];
            if (r[2] < x1) x1 = r[2];
            if (r[3] < y1) y1 = r[3];
        }
        double sx = (double)t.width / rt->width, sy = (double)t.height / rt->height;  // as set_viewport
        x0 = (int32_t)lround(x0 * sx), y0 = (int32_t)lround(y0 * sy), x1 = (int32_t)lround(x1 * sx),
        y1 = (int32_t)lround(y1 * sy);
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > (int32_t)t.width) x1 = (int32_t)t.width;
        if (y1 > (int32_t)t.height) y1 = (int32_t)t.height;
        if (x1 <= x0 || y1 <= y0) continue;
        [e setScissorRect:(MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)}];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
}

static id<MTLRenderPipelineState> clear_pipeline(MTLPixelFormat color, MTLPixelFormat depth, uint32_t mask, int info)
{
    static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *cache;
    static id<MTLLibrary> lib;
    if (!cache) {
        cache = [NSMutableDictionary new];
        NSString *src = @"#include <metal_stdlib>\n"
                         "using namespace metal;\n"
                         "struct V { float4 pos [[position]]; };\n"
                         "vertex V clear_vs(uint id [[vertex_id]], constant float *p [[buffer(0)]]) {\n"
                         "    V v; float2 uv = float2((id << 1) & 2, id & 2);\n"
                         "    v.pos = float4(uv * 2.0 - 1.0, p[4], 1.0); return v; }\n"
                         "struct F { float4 c [[color(0)]]; float d [[depth(any)]]; };\n"
                         "fragment F clear_fs(V in [[stage_in]], constant float *p [[buffer(0)]]) {\n"
                         "    F f; f.c = float4(p[0], p[1], p[2], p[3]); f.d = p[4]; return f; }\n";
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:src options:nil error:&error];
        if (!lib) bl_fatal("clear shader: %s", error.localizedDescription.UTF8String);
    }
    NSString *key = [NSString stringWithFormat:@"%lu/%lu/%u/%d", (unsigned long)color, (unsigned long)depth, mask, info];
    id<MTLRenderPipelineState> p = cache[key];
    if (p) return p;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"clear_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"clear_fs"];
    d.colorAttachments[0].pixelFormat = color;
    d.colorAttachments[0].writeMask = mask & 1 ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    // info: bit 0 the reflection info attachment, bit 1 the surfaces' colour, bit 2 their
    // facing, bit 3 how far they stand out, bit 4 FSR 3's reactive mask.
    if (info & 1) d.colorAttachments[1].pixelFormat = INFO_FORMAT, d.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
    if (info & 2) d.colorAttachments[2].pixelFormat = ALBEDO_FORMAT, d.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
    if (info & 4) d.colorAttachments[3].pixelFormat = SURFACE_FORMAT, d.colorAttachments[3].writeMask = MTLColorWriteMaskNone;
    if (info & 8) d.colorAttachments[4].pixelFormat = DISP_FORMAT, d.colorAttachments[4].writeMask = MTLColorWriteMaskNone;
    if (info & 16) d.colorAttachments[5].pixelFormat = REACTIVE_FORMAT, d.colorAttachments[5].writeMask = MTLColorWriteMaskNone;
    d.depthAttachmentPixelFormat = depth;
    d.stencilAttachmentPixelFormat = depth;
    NSError *error = nil;
    p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("clear pipeline: %s", error.localizedDescription.UTF8String);
    cache[key] = p;
    return p;
}

// Scaled StretchRect: one triangle covering the destination rectangle (set as the
// viewport) samples the source rectangle. p = {u0, v0, u1, v1} in normalized coordinates.
// With blend, the source (premultiplied alpha) is laid over the destination.
static id<MTLRenderPipelineState> stretch_pipeline(MTLPixelFormat color, int blend)
{
    static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *cache;
    static id<MTLLibrary> lib;
    if (!cache) {
        cache = [NSMutableDictionary new];
        NSString *src = @"#include <metal_stdlib>\n"
                         "using namespace metal;\n"
                         "struct V { float4 pos [[position]]; float2 uv; };\n"
                         "vertex V stretch_vs(uint id [[vertex_id]], constant float4 &p [[buffer(0)]]) {\n"
                         "    V v; float2 t = float2((id << 1) & 2, id & 2);\n"
                         "    v.pos = float4(t.x * 2.0 - 1.0, 1.0 - t.y * 2.0, 0.0, 1.0);\n"
                         "    v.uv = mix(p.xy, p.zw, t); return v; }\n"
                         "fragment float4 stretch_fs(V in [[stage_in]], texture2d<float> t [[texture(0)]],\n"
                         "                           sampler s [[sampler(0)]]) { return t.sample(s, in.uv); }\n";
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:src options:nil error:&error];
        if (!lib) bl_fatal("stretch shader: %s", error.localizedDescription.UTF8String);
    }
    NSNumber *key = @(color * 2 + (blend != 0));
    id<MTLRenderPipelineState> p = cache[key];
    if (p) return p;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"stretch_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"stretch_fs"];
    d.colorAttachments[0].pixelFormat = color;
    if (blend) {
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].sourceRGBBlendFactor = d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        d.colorAttachments[0].destinationRGBBlendFactor = d.colorAttachments[0].destinationAlphaBlendFactor =
            MTLBlendFactorOneMinusSourceAlpha;
    }
    NSError *error = nil;
    p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("stretch pipeline: %s", error.localizedDescription.UTF8String);
    cache[key] = p;
    return p;
}

static void stretch_draw_ex(id<MTLTexture> a, const uint32_t sr[4], id<MTLTexture> b, const uint32_t dr[4], int linear,
                            int blend)
{
    if (a == b) {  // a pass cannot sample its own target: copy the source first
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:a.pixelFormat
                                                                                     width:a.width height:a.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> copy = [mtl newTextureWithDescriptor:td];
        BLCompute *blit = stat_compute(__func__);
        [blit copyFromTexture:a toTexture:copy];
        [blit endEncoding];
        a = copy;
    }
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = b;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:stretch_pipeline(b.pixelFormat, blend)];
    [e setViewport:(MTLViewport){dr[0], dr[1], dr[2] - dr[0], dr[3] - dr[1], 0, 1}];
    float p[4] = {(float)sr[0] / a.width, (float)sr[1] / a.height, (float)sr[2] / a.width, (float)sr[3] / a.height};
    [e setVertexBytes:p length:sizeof p atIndex:0];
    [e setFragmentTexture:a atIndex:0];
    static id<MTLSamplerState> samp[2];
    if (!samp[linear]) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        samp[linear] = [mtl newSamplerStateWithDescriptor:sd];
    }
    [e setFragmentSamplerState:samp[linear] atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static void stretch_draw(id<MTLTexture> a, const uint32_t sr[4], id<MTLTexture> b, const uint32_t dr[4], int linear)
{
    stretch_draw_ex(a, sr, b, dr, linear, 0);
}

// --- shadows -----------------------------------------------------------------------------
//
// Bloodlines draws the shadows of characters and moving props into one 1024x1024 render
// target, each caster in a 128x128 or 256x256 viewport seen from its light, and then
// projects that atlas onto the surfaces under them, which darken by it. With BL_SHADOWS
// (the options' "Shadows" box):
//  - the atlas's Metal texture is BL_SHADOW_RES times the size (default 4). Draws into it
//    get their viewports, scissors and clears scaled to match (set_viewport,
//    d3d_render_clear); the receivers sample it with normalized coordinates and need no
//    change. A change of the setting redraws the old contents into the new texture.
//  - percentage-closer soft shadows where the receivers read the atlas (BL_PCSS, default
//    on): crisp where a shadow meets its caster, softer further from it. The receivers'
//    pixel shaders average five taps around the shadow's texel; their variant
//    shadow_receiver turns those reads into one lookup, bl_shadow_soft in d3d9_shader.c.
//    That needs the casters' depth, which the atlas does not keep: casters (variant
//    shadow_caster) write 1 - depth to the atlas's alpha, which the receivers never
//    write out, keeping the nearest (blend MAX); the atlas's clears leave alpha at 0.
//    Each caster's light-space depth row comes from its draw's constants, per 128-texel
//    cell of the atlas it covers (shadow_cells). Cells shared by small casters (blobs,
//    distant characters), casters drawn with a perspective projection and cells not seen
//    yet keep the game's own lookup.
static int env_shadow_res = 4, env_pcss = 1, env_pcss_show, env_contact = 1, env_contact_show;
static float env_pcss_soft = 0.03f, env_pcss_max = 4, env_pcss_search = 3;
static float env_contact_strength = 0.5f;
static int env_pshadow = 1, env_pshadow_show, env_pshadow_res = 512;
static float env_pshadow_strength = 0.5f, env_pshadow_near = 12, env_pshadow_soft = 6;
static struct d3d_shadow_cell shadow_cells[64];
static float shadow_rows[64][2][4];  // the x and y rows of each cell's caster (skin_through)
static unsigned long shadow_cell_drawn[64];  // the frame each cell's caster was last drawn in

// The atlas is a 1024x1024 A8R8G8B8 render target, but so is the water's refraction (the
// picture under its surface): the atlas is the one the game draws in parts, a caster's cell
// at a time (shadow_spot); the refraction is drawn whole.
static int atlas_shaped(const struct obj *tex)
{
    return tex && tex->type == OBJ_TEXTURE && (tex->usage & 1) && tex->width == 1024 && tex->height == 1024 &&
           tex->format == 21;  // A8R8G8B8
}

static int shadow_res_wanted(void) { return env_shadows ? env_shadow_res : 1; }

// With shadows the atlas keeps 16 bits a channel: its alpha holds the casters' depth, whose
// range is thousands of world units.
static MTLPixelFormat shadow_format_wanted(void)
{
    return env_shadows ? MTLPixelFormatRGBA16Unorm : MTLPixelFormatBGRA8Unorm;
}

static int obj_scale(const struct obj *o) { return o && o->gpu_scale > 1 ? o->gpu_scale : 1; }

static void shadow_settings(void)
{
    const char *r = getenv("BL_SHADOW_RES");
    if (r) env_shadow_res = atoi(r);
    env_shadow_res = env_shadow_res < 1 ? 1 : env_shadow_res > 4 ? 4 : env_shadow_res;
    if (getenv("BL_PCSS")) env_pcss = atoi(getenv("BL_PCSS")) != 0 || !strcmp(getenv("BL_PCSS"), "show");
    env_pcss_show = getenv("BL_PCSS") && !strcmp(getenv("BL_PCSS"), "show");
    if (env_pcss_show) env_pcss = 1;
    if (getenv("BL_PCSS_SOFT")) env_pcss_soft = (float)atof(getenv("BL_PCSS_SOFT"));
    if (getenv("BL_PCSS_MAX")) env_pcss_max = (float)atof(getenv("BL_PCSS_MAX"));
    if (getenv("BL_PCSS_SEARCH")) env_pcss_search = (float)atof(getenv("BL_PCSS_SEARCH"));
    const char *c = getenv("BL_CONTACT");
    if (c) env_contact = atoi(c) != 0 || !strcmp(c, "show"), env_contact_show = !strcmp(c, "show");
    if (getenv("BL_CONTACT_STRENGTH")) env_contact_strength = (float)atof(getenv("BL_CONTACT_STRENGTH"));
    env_contact_strength = env_contact_strength < 0 ? 0 : env_contact_strength > 1 ? 1 : env_contact_strength;
    const char *o = getenv("BL_PROP_SHADOWS");
    if (o) env_pshadow = atoi(o) != 0 || !strcmp(o, "show"), env_pshadow_show = !strcmp(o, "show");
    if (getenv("BL_PROP_SHADOWS_STRENGTH")) env_pshadow_strength = (float)atof(getenv("BL_PROP_SHADOWS_STRENGTH"));
    env_pshadow_strength = env_pshadow_strength < 0 ? 0 : env_pshadow_strength > 1 ? 1 : env_pshadow_strength;
    if (getenv("BL_PROP_SHADOWS_RES")) env_pshadow_res = atoi(getenv("BL_PROP_SHADOWS_RES"));
    env_pshadow_res = env_pshadow_res < 64 ? 64 : env_pshadow_res > 2048 ? 2048 : env_pshadow_res;
    if (getenv("BL_PROP_SHADOWS_NEAR")) env_pshadow_near = (float)atof(getenv("BL_PROP_SHADOWS_NEAR"));
    if (getenv("BL_PROP_SHADOWS_SOFT")) env_pshadow_soft = (float)atof(getenv("BL_PROP_SHADOWS_SOFT"));
    env_pshadow_soft = env_pshadow_soft < 0 ? 0 : env_pshadow_soft;
}

static int pcss_on(void) { return env_shadows && env_pcss && shadow_atlas; }
static int contact_on(void) { return env_shadows && env_contact; }

static int draws_to_atlas(const struct d3d_state *s)
{
    return shadow_atlas && s->render_target[0] && s->render_target[0]->owner == shadow_atlas;
}

// The shader variant and blending of casters and receivers (setup_draw).
static void shadow_variant(const struct d3d_state *s, BLShader *ps, struct pipe_key *k)
{
    if (!pcss_on()) return;
    if (draws_to_atlas(s)) {
        if (!s->vs) return;
        // Alpha keeps whichever of depth and 1 - depth is larger nearer the light: the
        // game's shadow projections have depth growing up or down. (Lights are above.)
        k->psv.shadow_caster = u2f(s->vs_f[10][2]) > 0 ? 2 : 1;
        k->write_mask |= 8;
        if (!k->blend[0]) k->blend[0] = 1, k->blend[1] = 2, k->blend[2] = 1, k->blend[3] = 1;  // ONE, ZERO, ADD
        k->blend[4] = 2, k->blend[5] = 2, k->blend[6] = 5;  // alpha: ONE, ONE, MAX
        return;
    }
    if (!ps->code) return;
    for (uint32_t i = 0; i < 8; i++)
        if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] == shadow_atlas) k->psv.shadow_receiver |= 1u << i;
}

static int invert4(const float m[4][4], float out[4][4])
{
    float a[4][8];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 8; j++) a[i][j] = j < 4 ? m[i][j] : (j - 4 == i);
    for (int c = 0; c < 4; c++) {
        int p = c;
        for (int i = c + 1; i < 4; i++)
            if (fabsf(a[i][c]) > fabsf(a[p][c])) p = i;
        if (fabsf(a[p][c]) < 1e-12f) return 0;
        for (int j = 0; j < 8; j++) {
            float t = a[c][j];
            a[c][j] = a[p][j], a[p][j] = t;
        }
        float d = 1 / a[c][c];
        for (int j = 0; j < 8; j++) a[c][j] *= d;
        for (int i = 0; i < 4; i++) {
            if (i == c) continue;
            float f = a[i][c];
            for (int j = 0; j < 8; j++) a[i][j] -= f * a[c][j];
        }
    }
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) out[i][j] = a[i][j + 4];
    return 1;
}

// After the constants (`r`: the rows taking world positions to clip space): a caster
// notes its cells, a receiver gets the lookup's parameters.
static void shadow_draw(const struct d3d_state *s, BLRender *e, const struct pipe_key *k,
                        const float (*r)[4], const struct d3d_vs_params *vp)
{
    const uint32_t *v = s->viewport;
    if (draws_to_atlas(s)) {
        float aw = (float)shadow_atlas->width, ah = (float)shadow_atlas->height;
        float lz = sqrtf(r[2][0] * r[2][0] + r[2][1] * r[2][1] + r[2][2] * r[2][2]);
        float lx = sqrtf(r[0][0] * r[0][0] + r[0][1] * r[0][1] + r[0][2] * r[0][2]);
        int ortho = fabsf(r[3][0]) + fabsf(r[3][1]) + fabsf(r[3][2]) < 1e-6f && fabsf(r[3][3] - 1) < 1e-4f;
        struct d3d_shadow_cell c = {
            {r[2][0], r[2][1], r[2][2], r[2][3]},
            {v[0] / aw, v[1] / ah, (v[0] + v[2]) / aw, (v[1] + v[3]) / ah},
            {lz > 0 ? 1 / lz : 0, lx * 0.5f * v[2] / aw, ortho && lz > 0 && s->vs && v[2] >= 128 && v[3] >= 128,
             r[2][2] > 0}};
        for (uint32_t y = v[1] / 128; y < 8 && y * 128 < v[1] + v[3]; y++)
            for (uint32_t x = v[0] / 128; x < 8 && x * 128 < v[0] + v[2]; x++) {
                shadow_cells[y * 8 + x] = c, shadow_cell_drawn[y * 8 + x] = frames;
                memcpy(shadow_rows[y * 8 + x][0], r[0], 16), memcpy(shadow_rows[y * 8 + x][1], r[1], 16);
            }
        return;
    }
    if (!k->psv.shadow_receiver) return;
    struct d3d_shadow_params p;
    memset(&p, 0, sizeof p);
    if (!invert4(r, p.inv)) return;  // shadow_cells' k.z stays: the game's lookup below
    p.vp[0] = (float)v[0], p.vp[1] = (float)v[1];
    p.vp[2] = v[2] ? 1.0f / v[2] : 0, p.vp[3] = v[3] ? 1.0f / v[3] : 0;
    p.ndc[0] = vp->clip_y, p.ndc[1] = vp->inv_viewport[0], p.ndc[2] = vp->inv_viewport[1], p.ndc[3] = env_pcss_soft;
    p.lim[0] = 0.75f / shadow_atlas->width, p.lim[1] = env_pcss_max, p.lim[2] = env_pcss_search;
    p.lim[3] = 0.5f / (shadow_atlas->width * (float)obj_scale(shadow_atlas));
    memcpy(p.cell, shadow_cells, sizeof p.cell);
    p.show[0] = (float)env_pcss_show;
    [e setFragmentBytes:&p length:sizeof p atIndex:2];
}

// Once a frame, between frames: the atlas at the scale the setting asks for.
static void shadow_frame_start(void)
{
    // BL_SHADOWS_AB=n: the setting flips every n frames (before/after pictures and timings).
    static long ab = -1;
    if (ab < 0) ab = getenv("BL_SHADOWS_AB") ? atol(getenv("BL_SHADOWS_AB")) : 0;
    if (ab > 0 && ((long)frames + 1) % ab == 0) {
        env_shadows = !env_shadows;
        fprintf(stderr, "[shadows] %s at frame %lu\n", env_shadows ? "on" : "off", frames + 1);
    }
    shadow_atlas_fit();
}

// The atlas at the scale and format the setting asks for, what it holds redrawn into the
// new texture.
static void shadow_atlas_fit(void)
{
    struct obj *t = shadow_atlas;
    if (!t || !t->gpu || (obj_scale(t) == shadow_res_wanted() &&
                          ((__bridge id<MTLTexture>)t->gpu).pixelFormat == shadow_format_wanted()))
        return;
    end_pass();
    id<MTLTexture> old = (__bridge id<MTLTexture>)t->gpu;
    for (uint32_t i = 0; i < t->nsubs; i++) d3d_render_free(t->subs[i]);
    d3d_render_free(t);  // `old` keeps the texture until it is copied
    shadow_atlas = t;    // which d3d_render_free let go
    id<MTLTexture> n = texture_of(t);
    uint32_t sr[4] = {0, 0, (uint32_t)old.width, (uint32_t)old.height}, dr[4] = {0, 0, (uint32_t)n.width, (uint32_t)n.height};
    stretch_draw(old, sr, n, dr, 1);
    t->blank = 0;
    fprintf(stderr, "[shadows] atlas now %lux%lu\n", (unsigned long)n.width, (unsigned long)n.height);
}

// The depth surface the game draws the atlas with is scaled with it: a pass covers only
// what all its targets cover.
static void shadow_match_depth(struct obj *color, struct obj *depth)
{
    // The atlas's Metal texture, and the scale its levels take from it, may not be made
    // yet: the scale it will have.
    int sc = color && color->owner && color->owner == shadow_atlas
                 ? (color->owner->gpu ? obj_scale(color->owner) : shadow_res_wanted())
                 : obj_scale(color);
    if (!color || !depth || sc == obj_scale(depth) || depth->width != color->width ||
        depth->height != color->height || (depth->owner && depth->owner->type == OBJ_DEVICE))
        return;
    if (depth->gpu) {
        id t = (__bridge_transfer id)depth->gpu;  // released when t goes out of scope
        (void)t;
        depth->gpu = NULL;
    }
    depth->gpu_scale = sc;
}

// Finds the atlas: the first atlas-shaped target drawn or cleared in part (`part`, or a
// viewport smaller than the target), made at once the size and format it needs.
static void shadow_spot(const struct d3d_state *s, int part)
{
    struct obj *c = s->render_target[0], *t = c ? c->owner : NULL;
    if (!t || t == shadow_atlas || !atlas_shaped(t)) return;
    if (!part && s->viewport[0] == 0 && s->viewport[1] == 0 && s->viewport[2] >= c->width && s->viewport[3] >= c->height)
        return;
    shadow_atlas = t;
    shadow_atlas_fit();
}

// Whether a draw samples the atlas: a shadow receiver.
static int draw_reads_atlas(const struct d3d_state *s)
{
    if (!shadow_atlas) return 0;
    for (int i = 0; i < 8; i++)
        if (s->texture[i] == shadow_atlas) return 1;
    return 0;
}

// --- ambient occlusion -------------------------------------------------------------------
//
// Ground-truth ambient occlusion (Jimenez et al. 2016, as in Intel's XeGTAO) from the
// back buffer's depth, once the world is drawn and before the view model and HUD
// (post_before_draw). The depth is turned back into view-space positions with the world
// view's projection, taken from its draws (note_projection). The passes, all but the last
// at half resolution: view depth from the depth buffer, and 4 smaller copies of it, each
// pixel a weighted average of 4 that leans to the farthest (XeGTAO's depth filter), which
// the longer steps read so that they land on stable values; the occlusion, 3 slices of 6
// steps a side whose angles and offsets follow a fixed 4x4 pattern; a depth-aware 4x4
// filter that averages the pattern out; and, at full resolution, a depth-aware upsample
// that multiplies the image by the result. The occlusion uses visibility bitmasks (Therrien,
// Levesque and Gilet 2023) in place of GTAO's two horizons: each slice's half circle
// around the normal is 32 sectors, spaced so that each carries the same share of
// cosine-weighted light, and every sample, taken to be BL_AO_THICKNESS deep, blocks only
// the sectors between its front and its back. Light then gets in behind thin things
// (railings, an arm) instead of the wall behind them darkening as if they were solid all
// the way back. The pattern is the same every frame and nothing is kept from the frame
// before: blended with last frame's, the occlusion a moving character casts on the floor
// stayed behind as a dark trail (the floor follows only the camera), and the image's own
// smoothing (FSR 3) takes the frames together; where the occlusion moves over what stays
// still, it is told to lean less on its history there (ao_react, fsr3_react). The upsample weights the four
// half-resolution pixels around by how close their depth is (ao_up). Pixels bright in the
// image (lamps, neon, lit signs) are left undarkened (ao_apply).
// As XeGTAO, the result is raised to a power before it is applied, which darkens corners
// and creases to what the eye expects.
// BL_AO=1 turns it on, BL_AO=show shows the occlusion alone; BL_AO_RADIUS
// (world units, default 64), BL_AO_THICKNESS (world units, default 16), BL_AO_POWER
// (default 2.2) and BL_AO_STRENGTH (default 1) tune it.

struct ao_params {
    float full[2], half[2];  // back buffer and half-resolution sizes
    float alpha, beta;       // depth d = alpha + beta / w
    float p00, p11;          // projection scales in x and y
    float radius, inv_radius2;
    float max_px, strength;  // max_px: largest radius in half-resolution pixels
    float thickness;         // how deep each sample is taken to be (world units)
    float mip_offset;        // steps longer than 2^this half-resolution pixels read the smaller depth copies
    float frame;             // the bounced light's under TAA: the frame number (its pattern turns with it), else 0
    float glow;              // 1: leave bright pixels (lamps, neon) undarkened as they get bright
    float slices;            // slices: the bounced light's fewer under TAA
    float power;             // the occlusion raised to this before it is applied (XeGTAO's final power)
    // The bounced light gathered along (ao_main_il, ssil_run): its strength (0 none), how
    // far it reaches (world units, and at most this many half-resolution pixels), the
    // light source's (ssil_volume) levels less one, and its fade with distance:
    // saturate(depth * mul + add).
    float il, il_radius, il_max_px, il_level, fade_mul, fade_add;
    // ao_apply: how much of the occlusion people (characters, marked in the reflection
    // info) take, where that info was drawn this frame (1: as everything else).
    float people;
};

// The full-resolution occlusion applied this frame and the frame before (for FSR 3's
// reactive mask, ao_react), and this frame's parameters.
static id<MTLTexture> ao_now, ao_before;
static unsigned long ao_now_frame = ~0ul, ao_before_frame = ~0ul;
static struct ao_params ao_now_params;

static NSString *const ao_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct AOP { float2 full, hsize; float alpha, beta, p00, p11, radius, inv_radius2, max_px, strength, thickness, mip_offset,\n"
     "             frame, glow, slices, power, il, il_radius, il_max_px, il_level, fade_mul, fade_add, people; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V ao_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     // View depth, 0 for the sky (cleared depth) and anything not drawn.
     "static float lin(constant AOP &a, float d) { return d >= 0.99999 || d <= 0.0 ? 0.0 : a.beta / (d - a.alpha); }\n"
     "fragment float ao_depth(V in [[stage_in]], depth2d<float> dt [[texture(0)]], constant AOP &a [[buffer(0)]]) {\n"
     "    uint2 p = min(uint2(in.pos.xy) * 2, uint2(a.full) - 1); return lin(a, dt.read(p)); }\n"
     "static float3 vpos(constant AOP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    if (w <= 0.0) w = 1e6;\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
          // A smaller copy of the view depth: of each 2x2, an average weighted to the
     // farthest, leaving out what is much nearer (the edge of something in front). The
     // sky (0 at the top level) counts as very far.
     "fragment float ao_mip(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant AOP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy) * 2, m = int2(src.get_width(), src.get_height()) - 1;\n"
     "    float4 d = float4(src.read(uint2(min(p, m))).x, src.read(uint2(min(p + int2(1, 0), m))).x,\n"
     "                      src.read(uint2(min(p + int2(0, 1), m))).x, src.read(uint2(min(p + int2(1, 1), m))).x);\n"
     "    d = select(d, float4(1e6), d <= 0.0);\n"
     "    float mx = max(max(d.x, d.y), max(d.z, d.w));\n"
     "    float range = 0.615 * 0.75 * a.radius, from = (1.0 - 0.615) * 0.75 * a.radius;\n"
     "    float4 w = saturate((d - mx) / range + from / range + 1.0);\n"
     "    return dot(w, d) / max(dot(w, float4(1.0)), 1e-6); }\n"
     "constant float bayer[16] = {0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5};\n"
     // The view depth at half-resolution pixel q from copy m (0 the full half-resolution
     // one); c: the centre of the pixel read, in half-resolution pixels.
     "static float zmip(texture2d<float> z0, texture2d<float> z1, texture2d<float> z2, texture2d<float> z3,\n"
     "                  texture2d<float> z4, int m, int2 q, thread float2 &c) {\n"
     "    uint2 r = uint2(q >> m);\n"
     "    c = (float2(r) + 0.5) * float(1 << m);\n"
     "    float w = m == 0 ? z0.read(r).x : m == 1 ? z1.read(r).x : m == 2 ? z2.read(r).x : m == 3 ? z3.read(r).x : z4.read(r).x;\n"
     "    return w <= 0.0 ? 1e6 : w; }\n"
     "constant float3 luma = float3(0.299, 0.587, 0.114);\n"
     // The bounced light's source where a sample is (ssil_volume: level lev, blended
     // between levels), as much as it gives off towards the pixel gathering (L: from that
     // pixel to it): its light times the share its surfaces face that way, the clamped
     // cosine's first two spherical-harmonic bands over their brightness-weighted facing
     // (1 facing it, a third side on, none facing away; a third whichever way where they
     // face every way). ao_main has none (a plain texture: never read).
     "static float3 vol_light(texture3d<float> rad, texture3d<float> dir, float2 uv, float lev, float3 L) {\n"
     "    constexpr sampler vs(filter::linear, address::clamp_to_edge);\n"
     "    float3 q = float3(uv, (lev + 0.5) / float(rad.get_depth()));\n"
     "    float4 d = dir.sample(vs, q);\n"
     "    return rad.sample(vs, q).rgb * saturate(0.25 - 0.5 * dot(d.xyz / max(d.w, 1e-4), L)) / 0.75; }\n"
     "static float3 vol_light(texture2d<float> rad, texture2d<float> dir, float2 uv, float lev, float3 L) { return 0.0; }\n"
     // The ssil_blur's depth edges, 2 bits each.
     "static float pack_edges(float4 e) {\n"
     "    e = round(saturate(e) * 3.05);\n"
     "    return dot(e, float4(64.0 / 255.0, 16.0 / 255.0, 4.0 / 255.0, 1.0 / 255.0)); }\n"
     // The occlusion at p; with il also the light bounced onto it from its source (rad,
     // dir: ssil_volume) and its depth edges: each sample's light for the sectors it is the
     // first to cover (Therrien et al.'s indirect light from the same bitmasks), so what is
     // nearer along a slice hides what is behind it.
     "template <typename T>\n"
     "static float trace(constant AOP &a, texture2d<float> zt, texture2d<float> z1, texture2d<float> z2,\n"
     "                   texture2d<float> z3, texture2d<float> z4, T rad, T dir, int2 p, bool il,\n"
     "                   thread float3 &bounce, thread float4 &edge) {\n"
     "    int2 hs = int2(a.hsize) - 1;\n"
     "    bounce = 0.0, edge = 1.0;\n"
     "    if (zt.read(uint2(p)).x <= 0.0) return 1.0;\n"
     "    float3 P = vpos(a, zt, p);\n"
     "    float3 l = vpos(a, zt, p - int2(1, 0)), r = vpos(a, zt, p + int2(1, 0));\n"
     "    float3 u = vpos(a, zt, p - int2(0, 1)), b = vpos(a, zt, p + int2(0, 1));\n"
     "    float3 dx = abs(r.z - P.z) < abs(P.z - l.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < abs(P.z - u.z) ? b - P : P - u;\n"
     "    float3 V = normalize(-P);\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    if (dot(N, V) < 0.0) N = -N;\n"
     "    if (il) {\n"
     // Depth edges, slope-aware (1 no edge, 0 an edge), as Godot's SSIL.
     "        float4 e = float4(l.z, r.z, u.z, b.z) - P.z;\n"
     "        e = min(abs(e), abs(e + e.yxwz));\n"
     "        edge = saturate(1.3 - e / (P.z * 0.040));\n"
     "    }\n"
     "    float rpx = min(a.radius * a.p00 * 0.5 * a.hsize.x / P.z, a.max_px);\n"
     "    if (rpx < 1.0) return 1.0;\n"
     "    float rfar = il ? min(a.il_radius * a.p00 * 0.5 * a.hsize.x / P.z, a.il_max_px) : 0.0;\n"
     "    float n0 = (bayer[(p.x & 3) + (p.y & 3) * 4] + 0.5) / 16.0;\n"
     "    float n1 = (bayer[((p.x + 2) & 3) + ((p.y + 1) & 3) * 4] + 0.5) / 16.0;\n"
     // With the bounced light under TAA the pattern turns each frame (golden-ratio steps),
     // and its history adds the frames up; the occlusion alone keeps it still (frame 0).
     "    n0 = fract(n0 + a.frame * 0.618034), n1 = fract(n1 + a.frame * 0.754878);\n"
     // The bounced light also takes FAR steps a side past the occlusion's radius, out to its
     // own, spaced out exponentially (denser near).
     "    const int SLICES = int(a.slices), STEPS = 6, FAR = il && rfar > rpx ? 10 : 0;\n"
     "    float vis = 0.0, wsum = 0.0;\n"
     "    float3 lit = 0.0;\n"
     "    for (int s = 0; s < SLICES; s++) {\n"
     "        float phi = (float(s) + n0) * (M_PI_F / float(SLICES));\n"
     "        float2 omega = float2(cos(phi), -sin(phi));\n"
     "        float3 sdir = float3(cos(phi), sin(phi), 0.0);\n"
     "        float3 ortho = sdir - dot(sdir, V) * V;\n"
     "        float3 axis = normalize(cross(sdir, V));\n"
     "        float3 pn = N - axis * dot(N, axis);\n"
     "        float plen = length(pn);\n"
     "        float cosn = saturate(dot(pn, V) / max(plen, 1e-4));\n"
     // Angles in the slice from the view direction, positive towards `dir` (the +omega
     // side on screen); the normal's half circle is n - pi/2 .. n + pi/2.
     "        float n = sign(dot(ortho, pn)) * acos(cosn);\n"
     // bits: the sectors the occlusion's samples cover; seen: those anything covers.
     "        uint bits = 0u, seen = 0u;\n"
     "        float3 got = 0.0;\n"
     "        for (int side = 0; side < 2; side++) {\n"
     "            float sd = side ? -1.0 : 1.0;\n"
     "            for (int k = 0; k < STEPS + FAR; k++) {\n"
     "                bool far = k >= STEPS;\n"
     "                float t = far ? (float(k - STEPS) + n1) / float(FAR) : (float(k) + n1) / float(STEPS);\n"
     "                float len = far ? rpx + (rfar - rpx) * (exp2(4.0 * t) - 1.0) / 15.0 : max(t * t * rpx, float(k) * 0.5 + 1.0);\n"
     "                int2 q = clamp(int2(float2(p) + 0.5 + sd * omega * len), int2(0), hs);\n"
     // Longer steps read the smaller copies (XeGTAO's mip offset, 3.3).
     "                int m = clamp(int(log2(len) - a.mip_offset), 0, 4);\n"
     "                float2 c;\n"
     "                float w = zmip(zt, z1, z2, z3, z4, m, q, c);\n"
     "                float2 ndc = float2(c.x * 2.0 / a.hsize.x - 1.0, 1.0 - c.y * 2.0 / a.hsize.y);\n"
     "                float3 d = float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w) - P;\n"
     "                float l2 = dot(d, d);\n"
     // Past the radius a sample fades out of the occlusion: kept for a share of the pixels,
     // which the filter averages. The bounced light keeps them all.
     "                float keep = saturate((1.0 - l2 * a.inv_radius2) * 2.5);\n"
     "                bool kept = !far && keep >= fract(n1 + float(k) * 0.618034 + float(side) * 0.5);\n"
     "                if (l2 < 1e-6 || (!kept && !il)) continue;\n"
     "                float3 L = d * rsqrt(l2), Lb = normalize(d - V * a.thickness);\n"
     "                float2 h = sd * acos(clamp(float2(dot(L, V), dot(Lb, V)), -1.0, 1.0)) - n;\n"
     // Sectors equal in cosine-weighted light: sin of the angle from the normal.
     "                h = 0.5 + 0.5 * sin(clamp(h, -M_PI_2_F, M_PI_2_F));\n"
     "                uint b0 = uint(round(min(h.x, h.y) * 32.0)), b1 = uint(round(max(h.x, h.y) * 32.0));\n"
     "                uint mask = b1 > b0 ? (b1 - b0 >= 32u ? 0xFFFFFFFFu : (1u << (b1 - b0)) - 1u) << b0 : 0u;\n"
     "                if (kept) bits |= mask;\n"
     "                if (il) {\n"
     // Its own thickness, deeper the further off the sample is (the occlusion's stays):
     // a far wall's edge hides what lies behind it for more than a few units.
     "                    float3 Li = normalize(d - V * (a.thickness + 0.05 * w));\n"
     "                    float2 hi = sd * acos(clamp(float2(dot(L, V), dot(Li, V)), -1.0, 1.0)) - n;\n"
     "                    hi = 0.5 + 0.5 * sin(clamp(hi, -M_PI_2_F, M_PI_2_F));\n"
     "                    uint i0 = uint(round(min(hi.x, hi.y) * 32.0)), i1 = uint(round(max(hi.x, hi.y) * 32.0));\n"
     "                    uint imask = i1 > i0 ? (i1 - i0 >= 32u ? 0xFFFFFFFFu : (1u << (i1 - i0)) - 1u) << i0 : 0u;\n"
     "                    uint fresh = imask & ~seen;\n"
     "                    seen |= imask;\n"
     // Its source at a level that grows with the step, so a thin neon strip is not
     // averaged away up close; fireflies tamed before the sum.
     "                    if (fresh != 0u && dot(d, N) > 0.0) {\n"
     "                        float3 col = vol_light(rad, dir, c / a.hsize, clamp(log2(len) - 2.0, 0.0, a.il_level), L);\n"
     "                        got += col / (1.0 + dot(col, luma)) * (float(popcount(fresh)) / 32.0);\n"
     "                    }\n"
     "                }\n"
     "            }\n"
     "        }\n"
     "        vis += plen * (1.0 - float(popcount(bits)) / 32.0), lit += plen * got, wsum += plen;\n"
     "    }\n"
     "    if (il) {\n"
     "        float3 g = lit / max(wsum, 1e-4);\n"
     "        g /= max(1.0 - dot(g, luma), 0.2);\n"
     "        bounce = a.il * g * saturate(P.z * a.fade_mul + a.fade_add);\n"
     "    }\n"
     // Weighted by how much of the normal each slice holds; an open half circle is 1
     // whichever way the surface faces.
     "    return saturate(vis / max(wsum, 1e-4)); }\n"
     // Kernels (post_traces runs them side by side with the contact shadows and the haze).
     "kernel void ao_main(texture2d<float> zt [[texture(0)]], texture2d<float> z1 [[texture(1)]],\n"
     "                    texture2d<float> z2 [[texture(2)]], texture2d<float> z3 [[texture(3)]],\n"
     "                    texture2d<float> z4 [[texture(4)]], texture2d<float, access::write> vis [[texture(6)]],\n"
     "                    constant AOP &a [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(gid >= uint2(a.hsize))) return;\n"
     "    float3 g; float4 e;\n"
     "    vis.write(float4(trace(a, zt, z1, z2, z3, z4, zt, zt, int2(gid), false, g, e)), gid); }\n"
     "kernel void ao_main_il(texture2d<float> zt [[texture(0)]], texture2d<float> z1 [[texture(1)]],\n"
     "                       texture2d<float> z2 [[texture(2)]], texture2d<float> z3 [[texture(3)]],\n"
     "                       texture2d<float> z4 [[texture(4)]], texture3d<float> rad [[texture(5)]],\n"
     "                       texture3d<float> dir [[texture(9)]],\n"
     "                       texture2d<float, access::write> vis [[texture(6)]],\n"
     "                       texture2d<float, access::write> il [[texture(7)]],\n"
     "                       texture2d<float, access::write> edges [[texture(8)]],\n"
     "                       constant AOP &a [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(gid >= uint2(a.hsize))) return;\n"
     "    float3 g; float4 e;\n"
     "    vis.write(float4(trace(a, zt, z1, z2, z3, z4, rad, dir, int2(gid), true, g, e)), gid);\n"
     "    il.write(float4(g, 1.0), gid), edges.write(float4(pack_edges(e)), gid); }\n"
     // Depth-aware 4x4 average: covers one tile of the pattern. Output: occlusion, depth.
     "fragment float2 ao_blur(V in [[stage_in]], texture2d<float> ao [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                        constant AOP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy), hs = int2(a.hsize) - 1;\n"
     "    float z = zt.read(uint2(p)).x;\n"
     "    if (z <= 0.0) return float2(1.0, 0.0);\n"
     "    float sum = 0.0, wsum = 0.0;\n"
     "    for (int j = -2; j < 2; j++)\n"
     "        for (int i = -2; i < 2; i++) {\n"
     "            uint2 q = uint2(clamp(p + int2(i, j), int2(0), hs));\n"
     "            float w = exp(-abs(zt.read(q).x - z) * 20.0 / z);\n"
     "            sum += ao.read(q).x * w, wsum += w;\n"
     "        }\n"
     "    return float2(sum / wsum, z); }\n"
     // To full resolution: the four half-resolution pixels around (occlusion, depth), each
     // weighted by how close its depth is to this pixel's (dt, the depth buffer), as the
     // bounced light's ssil_upscale, so a wall's occlusion does not spill onto the outline
     // of a character in front of it; where none is close, the closest one.
     "fragment float ao_up(V in [[stage_in]], texture2d<float> src [[texture(0)]], depth2d<float> dt [[texture(1)]],\n"
     "                     constant AOP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy);\n"
     "    float w = lin(a, dt.read(uint2(p)));\n"
     "    if (w <= 0.0) return 1.0;\n"
     "    float2 h = float2(p) * 0.5, t = fract(h);\n"  // half pixel q holds the depth of full pixel 2q
     "    int2 b = int2(floor(h)), hs = int2(a.hsize) - 1;\n"
     "    float sum = 0.0, ws = 0.0, best = 1e30, nearest = 1.0;\n"
     "    for (int j = 0; j < 2; j++)\n"
     "        for (int i = 0; i < 2; i++) {\n"
     "            float2 v = src.read(uint2(clamp(b + int2(i, j), int2(0), hs))).xy;\n"
     "            float dz = abs((v.y <= 0.0 ? 1e6 : v.y) - w) / w;\n"
     "            float wt = ((i ? t.x : 1.0 - t.x) * (j ? t.y : 1.0 - t.y) + 1e-3) * exp(-dz * 20.0);\n"
     "            sum += v.x * wt, ws += wt;\n"
     "            if (dz < best) best = dz, nearest = v.x;\n"
     "        }\n"
     "    return ws > 1e-4 ? sum / ws : nearest; }\n"
     // In the game's next pass on the back buffer: the image (read back, dst) times the
     // full-resolution occlusion. With glow, bright pixels (their brightest channel from 0.7
     // up to 1) are left as they are: lamps, neon and lit signs give off their own light.
     // People take only a.people of it: the reach (64 units) is several times a head, so at
     // full strength the hair, collar and shoulders shaded the whole face.
     "fragment float4 ao_apply(V in [[stage_in]], float4 dst [[color(0)]], texture2d<float> ao [[texture(0)]],\n"
     "                         texture2d<float> info [[texture(1)]], constant AOP &a [[buffer(0)]]) {\n"
     "    float s = a.people < 1.0 && info.read(uint2(in.pos.xy)).w < -0.5 ? a.strength * a.people : a.strength;\n"
     "    float o = mix(1.0, pow(ao.read(uint2(in.pos.xy)).x, a.power), s);\n"
     "    o = mix(o, 1.0, a.glow * smoothstep(0.7, 1.0, max(dst.r, max(dst.g, dst.b))));\n"
     "    return float4(dst.rgb * o, dst.a); }\n"
     "fragment float4 ao_show(V in [[stage_in]], texture2d<float> ao [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                        constant AOP &a [[buffer(0)]]) {\n"
     "    float s = a.people < 1.0 && info.read(uint2(in.pos.xy)).w < -0.5 ? a.strength * a.people : a.strength;\n"
     "    float o = mix(1.0, pow(ao.read(uint2(in.pos.xy)).x, a.power), s);\n"
     "    return float4(o, o, o, 1.0); }\n"
     // FSR 3's reactive mask (fsr3_native.inc) with the occlusion's change: last frame's
     // darkening where this pixel was (moved by the motion vectors) against the range of this
     // frame's around it; past a little difference FSR 3 leans less on its history there, so
     // a character's occlusion moving over a floor that stays still leaves no trail. With
     // `seen` (has_seen 1): the see-through draws' mask, kept where larger.
     "kernel void ao_react(texture2d<float> now [[texture(0)]], texture2d<float> before [[texture(1)]],\n"
     "                     texture2d<float> mv [[texture(2)]], texture2d<float> seen [[texture(3)]],\n"
     "                     texture2d<float, access::write> out [[texture(4)]], constant AOP &a [[buffer(0)]],\n"
     "                     constant float &has_seen [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "    int2 sz = int2(out.get_width(), out.get_height());\n"
     "    if (any(int2(gid) >= sz)) return;\n"
     "    float r = has_seen > 0.0 ? seen.read(gid).x : 0.0;\n"
     "    float2 q = float2(gid) + 0.5 + mv.read(gid).xy * float2(sz);\n"
     "    if (all(q >= 0.0) && all(q < float2(sz))) {\n"
     "        float lo = 1.0, hi = 0.0;\n"
     "        for (int j = -1; j <= 1; j++)\n"
     "            for (int i = -1; i <= 1; i++) {\n"
     "                float o = mix(1.0, pow(now.read(uint2(clamp(int2(gid) + int2(i, j), int2(0), sz - 1))).x, a.power), a.strength);\n"
     "                lo = min(lo, o), hi = max(hi, o);\n"
     "            }\n"
     "        constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "        float b = mix(1.0, pow(before.sample(s, q / float2(sz)).x, a.power), a.strength);\n"
     "        r = max(r, saturate((max(b - hi, lo - b) - 0.015) * 20.0));\n"
     "    }\n"
     "    out.write(float4(r), gid); }\n";

// kind 0: view depth (from the depth buffer); 1: occlusion (ao_occlusion);
// 2: filter; 3: multiply into the image; 4: show the occlusion alone; 5: a smaller copy of the view depth;
// 7: to full resolution. (1: the occlusion itself, a kernel: ao_kernel.)
// Kinds 3 and 4 draw in the game's pass, with its depth attachment (`depth`).
static id<MTLLibrary> ao_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:ao_source options:nil error:&error];
        if (!lib) bl_fatal("ambient occlusion shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// A compute pipeline for `name` in lib, made once (`cache` the caller's).
static id<MTLComputePipelineState> kernel_of(id<MTLLibrary> lib, NSString *name, id<MTLComputePipelineState> __strong *cache)
{
    if (*cache) return *cache;
    NSError *error = nil;
    *cache = [mtl newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&error];
    if (!*cache) bl_fatal("%s kernel: %s", name.UTF8String, error.localizedDescription.UTF8String);
    return *cache;
}

// The occlusion's kernels: 0 alone (ao_main), 1 with the bounced light (ao_main_il).
static id<MTLComputePipelineState> ao_kernel(int il)
{
    static id<MTLComputePipelineState> k[2];
    return kernel_of(ao_library(), il ? @"ao_main_il" : @"ao_main", &k[il]);
}

static id<MTLRenderPipelineState> ao_pipeline(int kind, MTLPixelFormat color, MTLPixelFormat depth)
{
    static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *cache;
    id<MTLLibrary> lib = ao_library();
    if (!cache) cache = [NSMutableDictionary new];
    NSString *key = [NSString stringWithFormat:@"%d/%lu/%lu", kind, (unsigned long)color, (unsigned long)depth];
    id<MTLRenderPipelineState> p = cache[key];
    if (p) return p;
    static NSString *const names[] = {@"ao_depth", @"", @"ao_blur", @"ao_apply", @"ao_show", @"ao_mip", @"", @"ao_up"};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"ao_vs"];
    d.fragmentFunction = [lib newFunctionWithName:names[kind]];
    d.colorAttachments[0].pixelFormat = color;
    d.depthAttachmentPixelFormat = depth;
    d.stencilAttachmentPixelFormat = depth;
    NSError *error = nil;
    p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("ambient occlusion pipeline: %s", error.localizedDescription.UTF8String);
    cache[key] = p;
    return p;
}

// Where the camera of a draw's x, y and w rows is (x, y and w all 0), in the space its
// vertices are in: the world for the map's brushes, the model's own for a prop's.
static void rows_camera(const float x[4], const float y[4], const float w[4], float c[3])
{
    const float *rows[3] = {x, y, w};
    c[0] = c[1] = c[2] = 0;
    for (int r = 0; r < 3; r++) {
        float l2 = rows[r][0] * rows[r][0] + rows[r][1] * rows[r][1] + rows[r][2] * rows[r][2];
        if (l2 <= 0) continue;
        for (int k = 0; k < 3; k++) c[k] -= rows[r][k] * rows[r][3] / l2;
    }
}

// The world camera of the frame before (taa_frame_end: where most of its world view's
// draws had it), for note_projection.
static float view_cam_last[3];
static int view_cam_known;

// Called for perspective draws of the world view to the back buffer: the first one after
// the depth buffer was last cleared gives the projection (a sky box drawn before the
// clear does not count). Draws of models carry the model transform in c8-c11 as well,
// which leaves the depth terms alone and only changes the x/y scales by its scale. A
// draw whose camera is far from the last frame's does not count either: a map's 3D sky
// (its small copy of the city, drawn first with its own camera and no clear after it)
// or a prop in its own space. Taken by those, the effects put the map's lights and the
// rain's cover round the sky's camera.
static void note_projection(const float r8[4], const float r9[4], const float r10[4], const float r11[4], float clip_y)
{
    if (view_state) return;
    if (view_cam_known) {
        float c[3];
        rows_camera(r8, r9, r11, c);
        float dx = c[0] - view_cam_last[0], dy = c[1] - view_cam_last[1], dz = c[2] - view_cam_last[2];
        if (dx * dx + dy * dy + dz * dz > 512.0f * 512.0f) return;
    }
    float ww = r11[0] * r11[0] + r11[1] * r11[1] + r11[2] * r11[2];
    if (ww <= 0) return;
    // z = alpha w + beta, with w the view depth: the z row is alpha times the w row plus
    // a constant. Dividing the x and y rows by the w row's length cancels a model scale.
    float alpha = (r10[0] * r11[0] + r10[1] * r11[1] + r10[2] * r11[2]) / ww;
    float lw = sqrtf(ww);
    view_proj.alpha = alpha;
    view_proj.beta = r10[3] - alpha * r11[3];
    view_proj.p00 = sqrtf(r8[0] * r8[0] + r8[1] * r8[1] + r8[2] * r8[2]) / lw;
    view_proj.p11 = sqrtf(r9[0] * r9[0] + r9[1] * r9[1] + r9[2] * r9[2]) / lw * clip_y;
    if (view_proj.beta != 0 && view_proj.p00 > 0 && view_proj.p11 > 0) view_state = 1;
    const float *rows[3] = {r8, r9, r11};
    for (int i = 0; i < 3; i++) {
        float l = sqrtf(rows[i][0] * rows[i][0] + rows[i][1] * rows[i][1] + rows[i][2] * rows[i][2]);
        for (int k = 0; k < 4; k++) view_rows[i][k] = l > 0 ? rows[i][k] / l : 0;
    }
    // Draws before this one (the 3D sky's) may have asked for the lights with the last
    // frame's camera: worked out again with this one's, else what is rebuilt from the
    // depth (the live lamps' rays) is a frame behind and, while the camera moves, sits
    // inside the surfaces.
    view_lights_frame = ~0ul;
}

// A texture for post_run, kept between frames (half resolution but for the copy of the
// world view).
static id<MTLTexture> ao_texture(int i, MTLPixelFormat pf, NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t[31];
    if (!t[i] || t[i].width != w || t[i].height != h || t[i].pixelFormat != pf) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h
                                                                                 mipmapped:NO];
        // The traces' kernels write 1, 9, 15, 21 and 25 (post_traces), the traced reflections 4
        // and 6 (rtr_run), the haze's fog_up 29; writable textures may not be kept
        // compressed, so only those.
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                   (i == 1 || i == 9 || i == 15 || i == 21 || i == 25 || i == 4 || i == 6 || i == 29 ? MTLTextureUsageShaderWrite : 0);
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

// One full-screen pass of ao_pipeline `kind` into `target`.
static void ao_pass4(int kind, id<MTLTexture> target, id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2,
                     id<MTLTexture> t3, const struct ao_params *a)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:ao_pipeline(kind, target.pixelFormat, MTLPixelFormatInvalid)];
    [e setFragmentTexture:t0 atIndex:0];
    [e setFragmentTexture:t1 atIndex:1];
    [e setFragmentTexture:t2 atIndex:2];
    [e setFragmentTexture:t3 atIndex:3];
    [e setFragmentBytes:a length:sizeof *a atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static void ao_pass(int kind, id<MTLTexture> target, id<MTLTexture> t0, id<MTLTexture> t1, const struct ao_params *a)
{
    ao_pass4(kind, target, t0, t1, nil, nil, a);
}

// The half-resolution view depth z's 4 smaller copies (kept between frames), made once a
// frame for the occlusion and the bounced light (ssil_run).
static id<MTLTexture> ao_mips[4];
static void ao_depth_copies(id<MTLTexture> z, const struct ao_params *a)
{
    static unsigned long made = ~0ul;
    if (made == frames) return;
    made = frames;
    NSUInteger w = z.width, h = z.height;
    id<MTLTexture> prev = z;
    for (int i = 0; i < 4; i++) {
        w = (w + 1) / 2, h = (h + 1) / 2;
        if (!ao_mips[i] || ao_mips[i].width != w || ao_mips[i].height != h) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                         width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            ao_mips[i] = [mtl newTextureWithDescriptor:td];
        }
        ao_pass(5, ao_mips[i], prev, nil, a);
        prev = ao_mips[i];
    }
}

// The bounced light's source (ssil_picture, ssil_vol_texture): its light, its facing, and
// each texel's facing and depth.
#define SSIL_LEVELS 5
static id<MTLTexture> ssil_volume[3];

// The occlusion into `raw` from the half-resolution view depth z and its smaller copies
// (ao_depth_copies, made before); with a picture (ssil_color) also the bounced light into
// `il` and its depth edges. In post_traces' encoder.
static void ao_occlusion(BLCompute *c, id<MTLTexture> raw, id<MTLTexture> z, const struct ao_params *a,
                         id<MTLTexture> picture, id<MTLTexture> il, id<MTLTexture> edges)
{
    [c setComputePipelineState:ao_kernel(picture != nil)];
    [c setTexture:z atIndex:0];
    for (int i = 0; i < 4; i++) [c setTexture:ao_mips[i] atIndex:(NSUInteger)i + 1];
    [c setTexture:picture ? picture : z atIndex:5];
    if (picture) [c setTexture:ssil_volume[1] atIndex:9];
    [c setTexture:raw atIndex:6];
    [c setTexture:il ? il : raw atIndex:7];
    [c setTexture:edges ? edges : raw atIndex:8];
    [c setBytes:a length:sizeof *a atIndex:0];
    [c dispatchAlongside:MTLSizeMake((z.width + 7) / 8, (z.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

// --- screen-space reflections ----------------------------------------------------------
//
// The game's shiny surfaces add a reflection cubemap to their colour: a picture of the
// room from one point, the same wherever it is seen from. With reflections on, the world
// view's shaders also write how much their cubemaps added and how much a white one would
// (reflection info, d3d_shader_variant reflection_info), and the trace replaces that
// share of the cubemap with what the screen shows where the reflected ray meets it.
// Passes after the ambient occlusion's view depth (half resolution): the trace, one ray a
// pixel drawn from the surface's GGX lobe (ray_dir: a mirror's on a smooth surface,
// spread on a rough one), walked through a pyramid of the depth (ssr_hiz) to where it
// meets something, as far as the screen's edge, with hits on the backs of surfaces
// dropped; under TAA, the blend with last frame's, following the reflected point; a
// filter over the reflection's footprint (sharp where things touch the surface, soft
// further off and on rough surfaces) that keeps to the surface's plane; and, at full
// resolution in the game's next pass on the back buffer, post_apply: a copy of the world
// view plus the reflections, upsampled from the reflective half-resolution pixels only. Elsewhere (off screen,
// behind things) the cubemap stays. Both are stronger at grazing angles (Schlick's
// Fresnel term, which the game's cubemaps lack).
// BL_SSR=show shows the reflections alone, BL_SSR=hits what the trace had to go on;
// BL_SSR_STRENGTH (default 1) scales them, BL_SSR_FRESNEL (default 3) is the extra
// reflection at a grazing angle, BL_SSR_BLUR (default 0.02) the blur per pixel of ray.

struct ssr_params {
    float full[2], half[2];  // back buffer and half-resolution sizes
    float p00, p11;          // projection scales in x and y
    float strength;          // of the reflections; 0: none this frame
    float max_dist, show;    // longest ray (world units); show the reflections (1) or the trace's inputs (2)
    float fresnel, blur;     // extra reflection at a grazing angle; blur radius per half-resolution pixel of ray
    float tonemap, expand;   // tone mapping: 0 off, 1 filmic, 3 Khronos PBR Neutral; 2 and 4 the same after
                             // expanding highlights by `expand` (0..1)
    float fog, skin;         // add the volumetric light (fog_run); use the scattered skin (skin_run)
    float bloom, exposure;   // add the glow this much (bloom_run); scale by the eye's exposure (1; 2 show it)
    float ssil, ssil_show;   // add the bounced light this much (ssil_run); show it alone
    float peak;              // the brightest the tone map goes, in the game's colours (1; HDR: hdr_peak)
    float wet;               // 1: wet_run's results this frame (the rain effects section)
    float glare;             // add the lamps' glare this much (glare_run)
    float frame;             // turns the rays' noise each frame (under TAA; 0 without)
    float gi;                // 1: the global illumination (gi_run) lights the world; 2: shown alone
    float gi_ambient;        // the game's own light kept under it (BL_GI_AMBIENT)
} __attribute__((aligned(8)));  // as the shader's, which starts with a float2

// The reflected ray's direction (ssr_trace, rtr_trace) from the view direction D, the
// surface's facing N (bumped) and its depth's G, and its roughness (-1 unknown: a
// mirror's, as glass and the game's own shiny surfaces were made): on a known rough
// surface one direction a frame drawn from the GGX lobe's visible normals (Dupuy and Benyoub
// 2023's spherical caps, its far tail trimmed off, which only adds noise), turned by
// interleaved gradient noise and, under TAA, by the frame (frame), which the blend over
// frames adds up. A smooth surface's lobe is a mirror's. A direction into the surface
// is bent along it.
#define SSR_RAY_SOURCE \
    "static float3 ray_dir(float3 D, float3 N, float3 G, float rough, float2 px, float frame) {\n" \
    "    if (rough <= 0.0) { float3 M = reflect(D, N); float mg = dot(M, G); return mg < 0.02 ? normalize(M + (0.02 - mg) * G) : M; }\n" \
    "    float al = max(rough * rough, 1e-3);\n" \
    "    float2 u = float2(fract(52.9829189 * fract(dot(px, float2(0.06711056, 0.00583715))) + frame * 0.618034),\n" \
    "                      fract(52.9829189 * fract(dot(px.yx + 17.0, float2(0.06711056, 0.00583715))) + frame * 0.754878));\n" \
    "    float3 T = normalize(abs(N.z) < 0.999 ? cross(float3(0.0, 0.0, 1.0), N) : float3(1.0, 0.0, 0.0)), B = cross(N, T);\n" \
    "    float3 V = -D, wi = float3(dot(V, T), dot(V, B), dot(V, N));\n" \
    "    float3 ws = normalize(float3(wi.xy * al, max(wi.z, 1e-4)));\n" \
    "    float phi = 2.0 * M_PI_F * u.x, z = (1.0 - 0.8 * u.y) * (1.0 + ws.z) - ws.z, st = sqrt(saturate(1.0 - z * z));\n" \
    "    float3 h = float3(st * cos(phi), st * sin(phi), z) + ws;\n" \
    "    h = normalize(float3(h.xy * al, max(h.z, 1e-4)));\n" \
    "    float3 R = reflect(D, h.x * T + h.y * B + h.z * N);\n" \
    "    float rg = dot(R, G);\n" \
    "    return rg < 0.02 ? normalize(R + (0.02 - rg) * G) : R; }\n"

static NSString *const ssr_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct SP { float2 full, hsize; float p00, p11, strength, max_dist, show, fresnel, blur, tonemap, expand,\n"
     "            fog, skin, bloom, exposure, ssil, ssil_show, peak, wet, glare, frame, gi, gi_ambient; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V ssr_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     "static float3 vpos(constant SP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    if (w <= 0.0) w = 1e6;\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     // The normal from neighbouring depths (the nearer side of an edge), facing the camera.
     "static float3 vnormal(constant SP &a, texture2d<float> zt, int2 p, float3 P) {\n"
     "    float3 l = vpos(a, zt, p - int2(1, 0)), r = vpos(a, zt, p + int2(1, 0));\n"
     "    float3 u = vpos(a, zt, p - int2(0, 1)), b = vpos(a, zt, p + int2(0, 1));\n"
     "    float3 dx = abs(r.z - P.z) < abs(P.z - l.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < abs(P.z - u.z) ? b - P : P - u;\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    return dot(N, P) > 0.0 ? -N : N; }\n"
     // View-space point to half-resolution pixel coordinates (centres at +0.5).
     "static float2 project(constant SP &a, float3 q) {\n"
     "    return float2((q.x * a.p00 / q.z + 1.0) * 0.5 * a.hsize.x, (1.0 - q.y * a.p11 / q.z) * 0.5 * a.hsize.y); }\n"
     "static float ign(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))); }\n"
     SSR_RAY_SOURCE
     // The depth pyramid the trace walks (ssr_hiz0, ssr_hiz): level 0 one over the
     // half-resolution view depth (0 the sky), each next level the largest (nearest) of
     // each 2x2 below it, 3 wide at an odd edge so the last cell covers the leftover pixels.
     "kernel void ssr_hiz0(texture2d<float> zt [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],\n"
     "                     uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= o.get_width() || g.y >= o.get_height()) return;\n"
     "    float w = zt.read(g).x;\n"
     "    o.write(float4(w > 0.0 ? 1.0 / w : 0.0), g); }\n"
     "kernel void ssr_hiz(texture2d<float> src [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],\n"
     "                    uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= o.get_width() || g.y >= o.get_height()) return;\n"
     "    uint2 sm = uint2(src.get_width(), src.get_height());\n"
     "    uint ex = g.x + 1u == o.get_width() && (sm.x & 1u) ? 3u : 2u, ey = g.y + 1u == o.get_height() && (sm.y & 1u) ? 3u : 2u;\n"
     "    float m = 0.0;\n"
     "    for (uint j = 0; j < ey; j++)\n"
     "        for (uint i = 0; i < ex; i++) m = max(m, src.read(min(g * 2u + uint2(i, j), sm - 1u)).x);\n"
     "    o.write(float4(m), g); }\n"
     // c: the colour where the ray meets the picture, times the confidence; the confidence
     // (-1: not reflective). aux: how far the ray went (half-resolution pixels; 1e4 no hit),
     // and the Fresnel factor.
     // The material's take on the rain (material_wet: 0, 1 or 2), on the surface facing's
     // roughness 3 apart (d3d9_shader.c ps_surface: 16 steps of roughness, 16 of how deep
     // the texture's cracks are, wet_main's; -1 and the cracks for unknown roughness).
     "static float surf_class(float w) { return floor((w + 1.5) / 3.0); }\n"
     "static float surf_rough(float w) {\n"
     "    float r = w - 3.0 * surf_class(w); return r < -0.5 ? -1.0 : floor(r * 16.0 + 1e-3) / 15.0; }\n"

     "struct TOut { float4 c [[color(0)]]; float4 aux [[color(1)]]; };\n"
     // surf: the surfaces' facing and roughness (surface_texture), all 0 where unknown.
     "fragment TOut ssr_trace(V in [[stage_in]], texture2d<float> zt [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                        texture2d<float> color [[texture(2)]], texture2d<float> surf [[texture(3)]],\n"
     "                        texture2d<float> wetn [[texture(4)]], texture2d<float> wetm [[texture(5)]],\n"
     "                        texture2d<float> hz [[texture(6)]], constant SP &a [[buffer(0)]]) {\n"
     "    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "    TOut o; o.c = float4(0.0, 0.0, 0.0, -1.0); o.aux = float4(1e4, 1.0, 0.0, -1.0);\n"
     "    int2 p = int2(in.pos.xy);\n"
     "    float4 wn = 0.0;\n"
     "    bool wet = false;\n"
     "    if (a.wet > 0.0) wn = wetn.read(uint2(p)), wet = wetm.read(uint2(p)).x > 0.01;\n"
     "    if (zt.read(uint2(p)).x <= 0.0 || (!wet && (a.strength <= 0.0 || info.sample(s, in.pos.xy / a.hsize).w < 0.004))) return o;\n"
     "    float3 P = vpos(a, zt, p), G = vnormal(a, zt, p, P), N = G, D = normalize(P);\n"
     "    float4 sf = surf.read(uint2(in.pos.xy * float2(surf.get_width(), surf.get_height()) / a.hsize));\n"
     "    if (wet) N = normalize(wn.xyz), o.aux.w = wn.w;\n"
     "    else if (dot(sf.xyz, sf.xyz) > 0.5) N = sf.xyz, o.aux.w = surf_rough(sf.w);\n"
     "    o.c.w = 0.0, o.aux.y = 1.0 + a.fresnel * pow(1.0 - saturate(dot(-D, N)), 5.0);\n"
     "    float3 R = ray_dir(D, N, G, o.aux.w, in.pos.xy, a.frame);\n"
     "    float len = a.max_dist;\n"
     "    if (R.z < 0.0) len = min(len, (P.z - 4.0) / -R.z);\n"
     "    if (len <= 0.0) return o;\n"
     "    float3 E = P + R * len;\n"
     "    float2 s0 = project(a, P), d = project(a, E) - s0;\n"
     "    float t1 = 1.0;\n"
     "    if (d.x > 1e-3) t1 = min(t1, (a.hsize.x - 0.5 - s0.x) / d.x); else if (d.x < -1e-3) t1 = min(t1, (0.5 - s0.x) / d.x);\n"
     "    if (d.y > 1e-3) t1 = min(t1, (a.hsize.y - 0.5 - s0.y) / d.y); else if (d.y < -1e-3) t1 = min(t1, (0.5 - s0.y) / d.y);\n"
     "    float dl = length(d);\n"
     "    if (dl * t1 < 2.0) return o;\n"
     "    float iz0 = 1.0 / P.z, iz1 = 1.0 / E.z;\n"
     // The walk through the depth pyramid (hierarchical tracing, as in Uludag's Hi-Z
     // reflections and McGuire and Mara's screen-space ray marching): one over the depth
     // changes linearly along the ray on screen, so each cell is passed whole while the
     // ray stays in front of the nearest thing in it, and looked into a level finer where
     // it goes behind. It starts a pixel out; the depth bias keeps the surface from meeting
     // itself. At the finest level a ray behind a pixel by more than its thickness (its
     // own depth's change across the pixel, at least 3% of the depth) has passed behind
     // it and goes on.
     "    float t = 1.0 / dl, hi = -1.0;\n"
     "    int level = 0, top = int(hz.get_num_mip_levels()) - 1;\n"
     "    float2 dir_step = step(0.0, d), inv = select(float2(1e30), 1.0 / d, abs(d) > 1e-6);\n"
     "    for (int i = 0; i < 96 && t < t1; i++) {\n"
     "        float cs = exp2(float(level));\n"
     "        int2 cell = int2(floor((s0 + d * t) / cs));\n"
     "        float2 tx = ((float2(cell) + dir_step) * cs - s0) * inv;\n"
     "        float te = min(min(abs(d.x) > 1e-6 ? tx.x : 1e30, abs(d.y) > 1e-6 ? tx.y : 1e30), t1);\n"
     "        uint2 lc = min(uint2(max(cell, int2(0))), uint2(hz.get_width(uint(level)), hz.get_height(uint(level))) - 1u);\n"
     "        float izn = hz.read(lc, uint(level)).x * 0.998;\n"
     "        float izt = mix(iz0, iz1, t);\n"
     "        float tz = (izn - iz0) / (iz1 - iz0);\n"
     "        bool behind = izt < izn;\n"
     "        if (behind || (iz1 < iz0 && tz < te)) {\n"
     "            if (!behind) t = max(t, tz);\n"
     "            if (level > 0) { level--; continue; }\n"
     "            float pz = hz.read(lc, 0u).x;\n"
     "            float rz = 1.0 / mix(iz0, iz1, t), sz = 1.0 / max(pz, 1e-9);\n"
     "            float span = abs(1.0 / mix(iz0, iz1, min(te, t1)) - rz);\n"
     "            if (pz > 0.0 && rz - sz < max(span * 2.0, sz * 0.03)) { hi = t; break; }\n"
     "            t = te + 0.02 / dl;\n"
     "        } else t = te + 0.02 / dl, level = min(level + 1, top);\n"
     "    }\n"
     "    if (hi < 0.0) return o;\n"
     "    int2 q = int2(s0 + d * hi);\n"
     // A ray going the way the surface it meets faces came from behind it.
     "    float3 H = vpos(a, zt, q);\n"
     "    if (dot(vnormal(a, zt, q, H), R) > 0.1) return o;\n"
     "    float2 uv = (s0 + d * hi) / a.hsize, edge = min(uv, 1.0 - uv);\n"
     // Fade out towards the screen's edges, the ray's end and rays coming back at the camera.
     "    float conf = saturate(min(edge.x, edge.y) * 12.0) * (1.0 - smoothstep(0.7, 1.0, hi)) * saturate(R.z * 2.0 + 1.0);\n"
     "    o.c = float4(color.sample(s, uv).rgb * conf, conf);\n"
     "    o.aux.x = dl * hi, o.aux.z = length(H - P);\n"
     "    return o; }\n"
     // The filter, after the blend over frames: 5 by 5 taps over the reflection's footprint,
     // the GGX lobe's spread over the ray's length (ax.x: in half-resolution pixels) and
     // the ray's own blur (BL_SSR_BLUR), wider the rougher, squeezed across the surface's
     // slope on screen as the surface is (a floor seen low is blurred less up and down).
     // Each tap counts by how near it lies to this pixel's plane and how alike its
     // roughness is, and less the brighter it is, so a lone bright hit does not spread; this
     // pixel is kept within its taps' range.
     "fragment float4 ssr_blur(V in [[stage_in]], texture2d<float> ssr [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                         texture2d<float> aux [[texture(2)]], constant SP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy), hs = int2(a.hsize) - 1;\n"
     "    float z = zt.read(uint2(p)).x;\n"
     "    float4 c = ssr.read(uint2(p));\n"
     "    if (z <= 0.0 || c.w < 0.0) return float4(0.0, 0.0, 0.0, -1.0);\n"
     "    float4 ax = aux.read(uint2(p));\n"
     "    float r = max(ax.w, 0.0), al = r * r, len = ax.x < 1e4 ? ax.x : 20.0;\n"
     "    float sigma = clamp(len * (a.blur + 0.6 * al) + 2.0 * al, 0.4, ax.w < 0.0 ? 2.0 : 8.0);\n"
     "    float3 P = vpos(a, zt, p), N = vnormal(a, zt, p, P);\n"
     "    float2 e = float2(N.x, -N.y);\n"
     "    float el = length(e);\n"
     "    e = el > 0.05 ? e / el : float2(0.0);\n"
     "    float squeeze = 1.0 - clamp(abs(dot(N, normalize(P))), 0.25, 1.0);\n"
     "    float sp = max(1.0, sigma * 0.5), k = -0.5 / (sigma * sigma);\n"
     "    float4 sum = 0.0, lo = float4(1e30), hi = float4(-1e30);\n"
     "    float wsum = 0.0;\n"
     "    for (int j = -2; j <= 2; j++)\n"
     "        for (int i = -2; i <= 2; i++) {\n"
     "            float2 o = float2(i, j) * sp;\n"
     "            float2 os = o - e * dot(o, e) * squeeze;\n"
     "            int2 q = clamp(p + int2(round(os)), int2(0), hs);\n"
     "            float4 v = ssr.read(uint2(q));\n"
     "            if (v.w < 0.0 || zt.read(uint2(q)).x <= 0.0) continue;\n"
     "            float pd = abs(dot(vpos(a, zt, q) - P, N)) / P.z * 32.0;\n"
     "            float rq = aux.read(uint2(q)).w;\n"
     "            rq = max(rq, 0.0);\n"
     "            float w = exp(dot(o, o) * k - pd * pd - abs(rq - r) * 8.0) / (1.0 + dot(v.rgb, float3(0.299, 0.587, 0.114)));\n"
     "            if (i != 0 || j != 0) lo = min(lo, v), hi = max(hi, v);\n"
     "            sum += v * w, wsum += w;\n"
     "        }\n"
     "    if (hi.w >= 0.0) {\n"
     "        float4 cc = clamp(c, lo, hi);\n"
     "        float wc = 1.0 / (1.0 + dot(c.rgb, float3(0.299, 0.587, 0.114)));\n"
     "        sum += (cc - c) * wc;\n"
     "    }\n"
     "    return sum / max(wsum, 1e-5); }\n"
     // Under TAA (post_run): the trace's reflections blended with last frame's blend,
     // before the filter. The history is kept within the 3x3 neighbourhood's mean and
     // spread (variance clipping, Salvi 2016), wider on rougher surfaces, whose sampled
     // rays are noisy, so it follows when the reflection really changes and drops what no
     // longer fits; rougher surfaces also keep more of it (up to about 25 frames, a mirror
     // about 7). Last frame's place is that of the reflected point (as
     // in AMD's FidelityFX SSSR): what a surface reflects appears behind it, as far again
     // as the ray went (the 3x3's average of the hits' lengths), on the same view ray, and
     // moves with the camera as that point would, not as the surface does. SSRH holds the
     // TAA's reprojection (taa_motion): this frame's NDC without its offset and depth
     // (alpha + beta / w) to last frame's clip space. Without a hit, the camera's motion
     // vectors at the surface (full resolution, texture coordinates).
     "struct SSRH { float4x4 reproj; float2 offset; float alpha, beta; };\n"
     "fragment float4 ssr_history(V in [[stage_in]], texture2d<float> cur [[texture(0)]],\n"
     "                            texture2d<float> hist [[texture(1)]], texture2d<float> mv [[texture(2)]],\n"
     "                            texture2d<float> zt [[texture(3)]], texture2d<float> aux [[texture(4)]],\n"
     "                            constant SP &a [[buffer(0)]], constant SSRH &r [[buffer(1)]]) {\n"
     "    int2 p = int2(in.pos.xy), hs = int2(a.hsize) - 1;\n"
     "    float4 c = cur.read(uint2(p));\n"
     "    if (c.w < 0.0) return c;\n"
     "    float4 m1 = 0.0, m2 = 0.0;\n"
     "    float len = 0.0, n = 0.0, nv = 0.0;\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            uint2 q = uint2(clamp(p + int2(i, j), int2(0), hs));\n"
     "            float4 v = cur.read(q);\n"
     "            if (v.w >= 0.0) m1 += v, m2 += v * v, nv += 1.0;\n"
     "            float l = aux.read(q).z;\n"
     "            if (l > 0.0) len += l, n += 1.0;\n"
     "        }\n"
     "    float2 m = mv.read(uint2(min(p * 2, int2(mv.get_width(), mv.get_height()) - 1))).xy;\n"
     "    if (n > 0.0) {\n"
     "        float3 P = vpos(a, zt, p);\n"
     "        float w = P.z * (1.0 + len / n / length(P));\n"
     "        float2 ndc = float2(in.pos.x / a.hsize.x * 2.0 - 1.0, 1.0 - in.pos.y / a.hsize.y * 2.0) - r.offset;\n"
     "        float4 pc = r.reproj * float4(ndc, r.alpha + r.beta / w, 1.0);\n"
     "        if (pc.w > 1e-6) m = (pc.xy / pc.w - ndc) * float2(0.5, -0.5);\n"
     "    }\n"
     "    float2 q = (in.pos.xy / a.hsize + m) * a.hsize;\n"
     "    if (any(q < 0.0) || any(q >= a.hsize)) return c;\n"
     "    float4 h = hist.read(uint2(q));\n"
     "    if (h.w < 0.0) return c;\n"
     "    float rough = aux.read(uint2(p)).w;\n"
     "    rough = max(rough, 0.0);\n"
     "    m1 /= nv;\n"
     "    float4 sd = sqrt(max(m2 / nv - m1 * m1, 0.0)) * (1.25 + 2.0 * rough);\n"
     "    return mix(clamp(h, m1 - sd, m1 + sd), c, mix(0.15, 0.04, saturate(rough * 1.6))); }\n"
     // The filmic tone map (a published SDR curve and chroma handling):
     // frame buffer 1.0 is 100 nits, paper white 250 nits. The curve maps each channel
     // (toe, linear section, exponential shoulder); the result's intensity in ICtCp is kept,
     // with the original chroma faded out towards white, and the two are blended 40:60.
     "static float filmic_smooth(float x, float e0, float e1) { float t = saturate((x - e0) / (e1 - e0)); return t * t * (3.0 - 2.0 * t); }\n"
     "constant float FILMIC_PEAK = 2.5, FILMIC_ALPHA = 0.25, FILMIC_MID = 0.2, FILMIC_LIN = 0.444, FILMIC_TOE = 1.28;\n"
     "static float filmic_curve(float x, float P) {\n"
     "    if (x < 0.0) return 0.0;\n"
     "    float k = (FILMIC_LIN - 1.0) / (FILMIC_ALPHA - 1.0);\n"
     "    float ka = P * FILMIC_LIN + P * k, kb = -P * k * exp(FILMIC_LIN / k), kc = -1.0 / (k * P);\n"
     "    if (x >= FILMIC_LIN * P) return ka + kb * exp(x * kc);\n"
     "    float wl = filmic_smooth(x, 0.0, FILMIC_MID);\n"
     "    return (1.0 - wl) * FILMIC_MID * pow(x / FILMIC_MID, FILMIC_TOE) + wl * x; }\n"
     "static float3 pq_encode(float3 l) {\n"
     "    float3 p = pow(max(l, 0.0), 0.1593017578125);\n"
     "    return pow((0.8359375 + 18.8515625 * p) / (1.0 + 18.6875 * p), 78.84375); }\n"
     "static float3 pq_decode(float3 n) {\n"
     "    float3 p = pow(max(n, 0.0), 1.0 / 78.84375);\n"
     "    return pow(max(p - 0.8359375, 0.0) / (18.8515625 - 18.6875 * p), 1.0 / 0.1593017578125); }\n"
     // Rec.2020 frame buffer values to ICtCp and back.
     "static float3 to_ictcp(float3 c) {\n"
     "    float3 lms = float3(dot(c, float3(1688, 2146, 262)), dot(c, float3(683, 2951, 462)), dot(c, float3(99, 309, 3688))) / 4096.0;\n"
     "    float3 q = pq_encode(lms * 0.01);\n"
     "    return float3(0.5 * (q.x + q.y), dot(q, float3(6610, -13613, 7003)) / 4096.0, dot(q, float3(17933, -17390, -543)) / 4096.0); }\n"
     "static float3 from_ictcp(float3 i) {\n"
     "    float3 q = float3(i.x + 0.00860904 * i.y + 0.11102963 * i.z, i.x - 0.00860904 * i.y - 0.11102963 * i.z,\n"
     "                      i.x + 0.56003134 * i.y - 0.32062717 * i.z);\n"
     "    float3 lms = pq_decode(q) * 100.0;\n"
     "    return float3(dot(lms, float3(3.4366066943, -2.5064521187, 0.0698454243)),\n"
     "                  dot(lms, float3(-0.7913295556, 1.9836004518, -0.1922708962)),\n"
     "                  dot(lms, float3(-0.0259498997, -0.0989137147, 1.1248636144))); }\n"
     "static float3 filmic(float3 srgb, float mode, float expand) {\n"
     "    float3 lin = select(pow((srgb + 0.055) / 1.055, 2.4), srgb / 12.92, srgb <= 0.04045);\n"
     // Highlights the game clamped at 1, pushed back up (inverse Reinhard on the brightest channel).
     "    if (mode > 1.5) { float m = max(max(lin.r, lin.g), lin.b); lin *= 1.0 / max(1.0 - expand * m, 1.0 - expand); }\n"
     "    float3 c = float3(dot(lin, float3(0.6274, 0.3293, 0.0433)), dot(lin, float3(0.0691, 0.9195, 0.0114)),\n"
     "                      dot(lin, float3(0.0164, 0.0880, 0.8956))) * FILMIC_PEAK;\n"
     "    float3 ucs = to_ictcp(c);\n"
     "    float3 skew = float3(filmic_curve(c.r, FILMIC_PEAK), filmic_curve(c.g, FILMIC_PEAK), filmic_curve(c.b, FILMIC_PEAK));\n"
     "    float3 su = to_ictcp(skew);\n"
     "    float target = to_ictcp(float3(FILMIC_PEAK)).x;\n"
     "    float chroma = 1.0 - filmic_smooth(ucs.x, 0.98 * target, 1.16 * target);\n"
     "    float3 scaled = from_ictcp(float3(su.x, ucs.y * chroma, ucs.z * chroma));\n"
     "    float3 o = min(mix(skew, scaled, 0.6), FILMIC_PEAK) / FILMIC_PEAK;\n"
     "    o = float3(dot(o, float3(1.6605, -0.5876, -0.0728)), dot(o, float3(-0.1246, 1.1329, -0.0083)),\n"
     "               dot(o, float3(-0.0182, -0.1006, 1.1187)));\n"
     "    o = saturate(o);\n"
     "    return select(1.055 * pow(o, 1.0 / 2.4) - 0.055, o * 12.92, o <= 0.0031308); }\n"
     // HDR: the filmic tone map at the screen's headroom H, as published except for
     // the toe's reach, on the game's light with white at its paper white (FILMIC_PEAK, 250
     // nits): the toe deepens only the darkest shades (below FILMIC_MID, 0.2 in place of the published
     // 0.538, since Bloodlines' dark rooms were made without a toe and its full reach hid
     // them), straight on to 0.444 of the peak (FILMIC_PEAK times
     // H), and the shoulder rolls the rest off into the peak; the ICtCp result weighs 0.6
     // against the per-channel curve. The light past white comes from the lightmaps, which
     // keep the map's own (the rebake section). The game's purest colours (neon, coloured
     // lamps) are taken towards the screen's wider range (P3), the more the purer they are,
     // so greys and skin stay as drawn; the result is kept within P3, outside sRGB as
     // negative values, which the extended-range screen shows. Values past white kept too.
     "static float3 filmic_full(float3 srgb, float H) {\n"
     "    float3 s = max(srgb, 0.0), lin = select(pow((s + 0.055) / 1.055, 2.4), s / 12.92, s <= 0.04045);\n"
     "    float P = FILMIC_PEAK, Ph = FILMIC_PEAK * H;\n"
     "    float3 c = float3(dot(lin, float3(0.6274, 0.3293, 0.0433)), dot(lin, float3(0.0691, 0.9195, 0.0114)),\n"
     "                      dot(lin, float3(0.0164, 0.0880, 0.8956)));\n"
     "    float3 w = float3(dot(lin, float3(0.7538, 0.1986, 0.0476)), dot(lin, float3(0.0457, 0.9418, 0.0125)),\n"
     "                      dot(lin, float3(-0.0012, 0.0176, 0.9836)));\n"
     "    float hi = max(max(lin.r, lin.g), lin.b), sat = hi > 1e-5 ? 1.0 - min(min(lin.r, lin.g), lin.b) / hi : 0.0;\n"
     "    c = mix(c, w, sat * sat) * P;\n"
     "    float3 ucs = to_ictcp(c);\n"
     "    float3 skew = float3(filmic_curve(c.r, Ph), filmic_curve(c.g, Ph), filmic_curve(c.b, Ph));\n"
     "    float3 su = to_ictcp(skew);\n"
     "    float target = to_ictcp(float3(Ph)).x;\n"
     "    float chroma = 1.0 - filmic_smooth(ucs.x, 0.98 * target, 1.16 * target);\n"
     "    float3 scaled = from_ictcp(float3(su.x, ucs.y * chroma, ucs.z * chroma));\n"
     "    float3 o = min(mix(skew, scaled, 0.6), Ph) / P;\n"
     "    o = max(float3(dot(o, float3(1.3436, -0.2822, -0.0614)), dot(o, float3(-0.0653, 1.0758, -0.0105)),\n"
     "                   dot(o, float3(0.0028, -0.0196, 1.0168))), 0.0);\n"
     "    o = float3(dot(o, float3(1.2249, -0.2249, 0.0)), dot(o, float3(-0.0421, 1.0421, 0.0)),\n"
     "               dot(o, float3(-0.0196, -0.0786, 1.0983)));\n"
     "    float3 a = abs(o);\n"
     "    return sign(o) * select(1.055 * pow(a, 1.0 / 2.4) - 0.055, a * 12.92, a <= 0.0031308); }\n"
     // Khronos PBR Neutral (the reference version), on linear sRGB.
     "static float3 pbr_neutral(float3 srgb, float mode, float expand) {\n"
     "    float3 c = select(pow((srgb + 0.055) / 1.055, 2.4), srgb / 12.92, srgb <= 0.04045);\n"
     "    if (mode > 3.5) { float m = max(max(c.r, c.g), c.b); c *= 1.0 / max(1.0 - expand * m, 1.0 - expand); }\n"
     "    const float start = 0.8 - 0.04, desat = 0.15;\n"
     "    float x = min(c.r, min(c.g, c.b));\n"
     "    c -= x < 0.08 ? x - 6.25 * x * x : 0.04;\n"
     "    float peak = max(c.r, max(c.g, c.b));\n"
     "    if (peak >= start) {\n"
     "        const float d = 1.0 - start;\n"
     "        float np = 1.0 - d * d / (peak + d - start);\n"
     "        c *= np / peak;\n"
     "        c = mix(c, float3(np), 1.0 - 1.0 / (desat * (peak - np) + 1.0));\n"
     "    }\n"
     "    c = saturate(c);\n"
     "    return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308); }\n"
     // HDR output: the picture in linear light, 1 at normal white (the sRGB curve carried on
     // past 1). post_apply's tone map (filmic_full) took the world view's highlights past white
     // up to the peak (hdr_peak), and its colours outside sRGB as negative values, for the
     // screen's wider range; the HUD and view model stay within white. `preview` writes the
     // result divided by the headroom, in sRGB, for dumps.
     "struct HP { float headroom, preview, pad0, pad1; };\n"
     "fragment float4 hdr_present(V in [[stage_in]], texture2d<float> pic [[texture(0)]], constant HP &h [[buffer(0)]]) {\n"
     "    float3 c = pic.read(uint2(in.pos.xy)).rgb, a = abs(c);\n"
     "    float H = h.headroom;\n"
     "    float3 o = clamp(sign(c) * select(pow((a + 0.055) / 1.055, 2.4), a / 12.92, a <= 0.04045), -1.0, H);\n"
     "    if (h.preview > 0.0) {\n"
     "        o = saturate(o / H);\n"
     "        return float4(select(1.055 * pow(o, 1.0 / 2.4) - 0.055, o * 12.92, o <= 0.0031308), 1.0);\n"
     "    }\n"
     "    return float4(o, 1.0); }\n"
     // Full resolution, in the game's next pass on the back buffer: the world view again,
     // with the reflections in place of that share of the cubemaps.
     // The world view to light units and back (as gi_source's, which says why).
     "static float3 gi_expand(float3 c) {\n"
     "    float3 l = saturate(select(pow((max(c, 0.0) + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045));\n"
     "    return l / (1.05 - l); }\n"
     "static float3 gi_compress(float3 e) {\n"
     "    float3 l = 1.05 * e / (1.0 + max(e, 0.0));\n"
     "    return select(1.055 * pow(l, 1.0 / 2.4) - 0.055, l * 12.92, l <= 0.0031308); }\n"
     "static float3 picture(texture2d<float> base, texture2d<float> info, texture2d<float> skin, float sk, int2 q) {\n"
     "    return sk > 0.0 && info.read(uint2(q)).w < -0.5 ? skin.read(uint2(q)).rgb : base.read(uint2(q)).rgb; }\n"
     "fragment float4 post_apply(V in [[stage_in]], texture2d<float> base [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                           texture2d<float> ssr [[texture(2)]], texture2d<float> aux [[texture(3)]],\n"
     "                           texture2d<float> fogt [[texture(4)]], texture2d<float> skin [[texture(5)]],\n"
     "                           texture2d<float> glow [[texture(6)]], texture2d<float> bounce [[texture(7)]],\n"
     "                           texture2d<float> alb [[texture(8)]], texture2d<float> wetn [[texture(9)]],\n"
     "                           texture2d<float> wetm [[texture(10)]], texture2d<float> glaret [[texture(11)]],\n"
     "                           texture2d<float> wetg [[texture(12)]], texture2d<float> git [[texture(13)]],\n"
     "                           constant SP &a [[buffer(0)]], constant float *eye [[buffer(1)]]) {\n"
     "    int2 p = int2(in.pos.xy);\n"
     "    float4 c = base.read(uint2(p));\n"
     // Characters' pixels come from the scattered skin picture (in red for the options'
     // "show"). (Without reflections or skin the info texture is not bound.)
     "    float3 col = picture(base, info, skin, a.skin, p);\n"
     "    if (a.skin > 1.5 && info.read(uint2(p)).w < -0.5) col = float3(1.0, 0.1, 0.1);\n"
     // The global illumination (gi_run), in light units: the picture less the game's flat
     // light, which the gather gives back from where it comes, plus the gathered light times
     // the surface's colour; what lay past white (HDR) stays on top. The flat light is the
     // light a pixel has (the picture over its colour) up to 0.3, of which BL_GI_AMBIENT
     // stays, so the shadows give theirs up and the lit places keep their lamps' light.
     // Characters (skinned, the surfaces' colour's alpha 1, or 0.15 glowing) keep all of
     // theirs: the game lights them from its lights as they stand, not with flat light the
     // gather stands for, and without it they went near black. "show": the light alone, on grey.
     "    if (a.gi > 0.0) {\n"
     "        float4 g = git.read(uint2(p)), ab = alb.read(uint2(p));\n"
     "        float3 al = pow(saturate(ab.rgb), 2.2), e = gi_expand(col);\n"
     "        bool chr = ab.a > 0.9 || abs(ab.a - 0.15) < 0.012;\n"
     "        if (!chr) e -= (1.0 - a.gi_ambient) * g.a * min(e, al * 0.3);\n"
     "        col = a.gi > 1.5 ? gi_compress(g.rgb * 0.5) : gi_compress(e + g.rgb * al) + max(col - 1.0, 0.0);\n"
     "    }\n"
     "    constexpr sampler wls(filter::linear, address::clamp_to_edge);\n"
     "    float2 wm = 0.0;\n"
     "    if (a.wet > 0.0 && info.read(uint2(p)).w > -0.5) wm = wetm.sample(wls, (float2(p) + 0.5) / a.full).xy;\n"
     "    if (a.strength > 0.0 || wm.x > 0.01) {\n"
     "        float4 f = info.read(uint2(p)), r = 0.0;\n"
     "        float F = 1.0;\n"
     "        if ((a.strength > 0.0 && f.w > 0.004) || wm.x > 0.01) {\n"
     // Bilinear from the half-resolution pixels around, leaving out those that are not
     // reflective (an object in front), so their edges do not bleed in.
     "            float2 h = (float2(p) + 0.5) * 0.5 - 0.5, t = fract(h);\n"
     "            int2 b = int2(floor(h)), hs = int2(a.hsize) - 1;\n"
     "            float fs = 0.0, ws = 0.0;\n"
     "            for (int j = 0; j < 2; j++)\n"
     "                for (int i = 0; i < 2; i++) {\n"
     "                    uint2 q = uint2(clamp(b + int2(i, j), int2(0), hs));\n"
     "                    float4 v = ssr.read(q);\n"
     "                    if (v.w < 0.0) continue;\n"
     "                    float w = (i ? t.x : 1.0 - t.x) * (j ? t.y : 1.0 - t.y);\n"
     "                    r += v * w, fs += aux.read(q).y * w, ws += w;\n"
     "                }\n"
     "            if (ws > 1e-4) r /= ws, F = fs / ws;\n"
     "        }\n"
     "        if (a.strength <= 0.0) {}\n"
     "        else if (a.show > 1.5) col = float3(f.w, r.a, length(f.rgb));\n"
     "        else if (a.show > 0.0) col = f.w > 0.004 ? F * r.rgb : col * 0.25;\n"
     // The cubemap's share is taken out, never more than the pixel holds: where the game
     // drew over the surface later (a decal) without the info target, its share stays the
     // surface's and would take the pixel below black.
     "        else if (f.w > 0.004) {\n"
     "            float3 e = min(f.rgb, max(col, 0.0));\n"
     "            col += a.strength * (F * (max(f.w, 0.0) * r.rgb + (1.0 - r.a) * e) - e);\n"
     "        }\n"
     "        if (wm.x > 0.01) {\n"
     "            float2 uv = (float2(p) + 0.5) / a.full;\n"
     "            float3 N = normalize(wetn.sample(wls, uv).xyz + float3(0.0, 0.0, -1e-4));\n"
     "            float3 D = normalize(float3((uv.x * 2.0 - 1.0) / a.p00, (1.0 - uv.y * 2.0) / a.p11, 1.0));\n"
     "            float f5 = pow(1.0 - saturate(dot(-D, N)), 5.0);\n"
     "            float R = wm.x * mix(0.05 + 0.5 * f5, 0.1 + 0.9 * f5, wm.y);\n"
          // The lamps' glints where the reflection does not already show them brighter.
     "            col = col * (1.0 - wm.x * (0.35 + 0.15 * wm.y)) + max(R * r.rgb, wm.x * wetg.sample(wls, uv).rgb);\n"
     "        }\n"
     "    }\n"
     // Dry hard ground's faint lamp glints (wet_main, a.sheen); the wet ground's are above.
     "    if (a.wet > 0.0 && wm.x <= 0.01 && a.show <= 0.0) col += wetg.sample(wls, (float2(p) + 0.5) / a.full).rgb;\n"
     // The bounced light (ssil_run) on the surface's own colour (albedo_texture).
     "    if (a.ssil > 0.0 || a.ssil_show > 0.0) {\n"
     "        float3 b = bounce.read(uint2(p)).rgb;\n"
     "        col = a.ssil_show > 1.5 ? alb.read(uint2(p)).rgb : a.ssil_show > 0.0 ? b : col + a.ssil * b * alb.read(uint2(p)).rgb;\n"
     "    }\n"
     "    if (a.fog > 0.0) {\n"
     "        constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "        float4 f = fogt.sample(ls, (float2(p) + 0.5) / a.full);\n"
     "        col = col * f.w + f.rgb;\n"
     "    }\n"
     // The eye's exposure, then the glow (bloom section).
     "    if (a.exposure > 0.0 || a.bloom > 0.0) {\n"
     "        constexpr sampler gs(filter::linear, address::clamp_to_edge);\n"
     "        if (a.exposure > 0.0) col *= eye[0];\n"
     "        if (a.bloom > 1.5) col = glow.sample(gs, (float2(p) + 0.5) / a.full).rgb;\n"
     "        else if (a.bloom > 0.0) col += a.bloom * glow.sample(gs, (float2(p) + 0.5) / a.full).rgb;\n"
     "    }\n"
     "    if (a.glare > 0.0) {\n"
     "        constexpr sampler gs(filter::linear, address::clamp_to_edge);\n"
     "        col += a.glare * glaret.sample(gs, (float2(p) + 0.5) / a.full).rgb;\n"
     "    }\n"
     // The tone map. On a normal screen (peak 1) a soft shoulder from 0.75 to white with
     // the exposure or glow on, as it always has been (by the brightest channel, so the
     // hue stays), and otherwise a clip at white as an 8-bit back buffer did. With HDR
     // (peak, in the game's colours, above 1) the whole filmic tone map at the screen's (filmic_full).
     "    if (a.tonemap == 0.0 && a.peak > 1.001) {\n"
     "        col = filmic_full(col, pow((a.peak + 0.055) / 1.055, 2.4));\n"
     "    } else if (a.tonemap == 0.0) {\n"
     "        float k = a.exposure <= 0.0 && a.bloom <= 0.0 ? 1.0 : 0.75, m = max(max(col.r, col.g), col.b);\n"
     "        if (m > k) col *= (k + (1.0 - k) * (1.0 - exp(-(m - k) / (1.0 - k)))) / m;\n"
     "    }\n"
     "    if (a.tonemap > 2.5) col = pbr_neutral(saturate(col), a.tonemap, a.expand);\n"
     "    else if (a.tonemap > 0.0) col = filmic(saturate(col), a.tonemap, a.expand);\n"
     "    if (a.exposure > 1.5 && p.y < 12) col = float(p.x) < a.full.x * eye[0] * 0.5 ? float3(1.0, 0.8, 0.0) : float3(0.1);\n"
     // With HDR the colours outside sRGB stay (negative; filmic_full).
     "    return float4(clamp(col, a.peak > 1.001 ? -1.0 : 0.0, a.peak), c.a); }\n";

// kind 0: trace (a second target for the ray's length and Fresnel factor); 1: filter;
// 2: post_apply, in the game's pass with its depth attachment (`depth`); 4: the blend
// with last frame's reflections under TAA.
#define SSR_AUX_FORMAT MTLPixelFormatRGBA16Float
static id<MTLLibrary> ssr_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:ssr_source options:nil error:&error];
        if (!lib) bl_fatal("reflection shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

static id<MTLRenderPipelineState> ssr_pipeline(int kind, MTLPixelFormat color, MTLPixelFormat depth)
{
    static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *cache;
    id<MTLLibrary> lib = ssr_library();
    if (!cache) cache = [NSMutableDictionary new];
    NSString *key = [NSString stringWithFormat:@"%d/%lu/%lu", kind, (unsigned long)color, (unsigned long)depth];
    id<MTLRenderPipelineState> p = cache[key];
    if (p) return p;
    static NSString *const names[] = {@"ssr_trace", @"ssr_blur", @"post_apply", @"hdr_present", @"ssr_history"};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"ssr_vs"];
    d.fragmentFunction = [lib newFunctionWithName:names[kind]];
    d.colorAttachments[0].pixelFormat = color;
    if (kind == 0) d.colorAttachments[1].pixelFormat = SSR_AUX_FORMAT;
    d.depthAttachmentPixelFormat = depth;
    d.stencilAttachmentPixelFormat = depth;
    NSError *error = nil;
    p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("reflection pipeline: %s", error.localizedDescription.UTF8String);
    cache[key] = p;
    return p;
}

// The trace's surface facing (surface_texture this frame, or an empty one).
static id<MTLTexture> ssr_surface;

// The depth pyramid ssr_trace walks (ssr_hiz0, ssr_hiz), from the half-resolution view
// depth z: one over the depth, then the nearest of each 2x2, down to a few pixels.
static id<MTLTexture> ssr_hiz;
static void ssr_hiz_build(id<MTLTexture> z)
{
    static id<MTLTexture> views[16];
    static id<MTLComputePipelineState> k0, k1;
    if (!ssr_hiz || ssr_hiz.width != z.width || ssr_hiz.height != z.height) {
        NSUInteger levels = 1, m = MAX(z.width, z.height);
        while ((m >> levels) >= 4 && levels < 16) levels++;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                      width:z.width height:z.height mipmapped:YES];
        td.mipmapLevelCount = levels;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        ssr_hiz = [mtl newTextureWithDescriptor:td];
        for (NSUInteger l = 0; l < levels; l++)
            views[l] = [ssr_hiz newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D
                                                       levels:NSMakeRange(l, 1) slices:NSMakeRange(0, 1)];
    }
    kernel_of(ssr_library(), @"ssr_hiz0", &k0), kernel_of(ssr_library(), @"ssr_hiz", &k1);
    BLCompute *e = stat_compute("ssr_hiz");
    for (NSUInteger l = 0; l < ssr_hiz.mipmapLevelCount; l++) {
        NSUInteger w = views[l].width, h = views[l].height;
        [e setComputePipelineState:l ? k1 : k0];
        [e setTexture:l ? views[l - 1] : z atIndex:0];
        [e setTexture:views[l] atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }
    [e endEncoding];
}
static id<MTLTexture> wet_normals, wet_amounts, wet_glints;  // the rain effects section's (wet_run)

// ssr_history's SSRH: the TAA's reprojection (set by taa_motion) and the depth's alpha and beta.
static struct { float reproj[4][4]; float offset[2]; float alpha, beta; } ssr_reproj;

// One full-screen pass of ssr_pipeline `kind` into `target` (and `target2` for the trace).
static void ssr_pass(int kind, id<MTLTexture> target, id<MTLTexture> target2, id<MTLTexture> t0, id<MTLTexture> t1,
                     id<MTLTexture> t2, const struct ssr_params *a)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (target2) {
        rp.colorAttachments[1].texture = target2;
        rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[1].storeAction = MTLStoreActionStore;
    }
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:ssr_pipeline(kind, target.pixelFormat, MTLPixelFormatInvalid)];
    [e setFragmentTexture:t0 atIndex:0];
    [e setFragmentTexture:t1 atIndex:1];
    [e setFragmentTexture:t2 atIndex:2];
    if (kind == 0) {
        [e setFragmentTexture:ssr_surface atIndex:3];
        [e setFragmentTexture:a->wet > 0 ? wet_normals : ssr_surface atIndex:4];
        [e setFragmentTexture:a->wet > 0 ? wet_amounts : ssr_surface atIndex:5];
        [e setFragmentTexture:ssr_hiz atIndex:6];
    }
    [e setFragmentBytes:a length:sizeof *a atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// The blend with last frame's reflections (ssr_history) into `next`: this frame's
// trace `cur`, last frame's blend `prev`, the camera's motion vectors `mv`, and the view
// depth and trace's aux it follows the reflected point by.
static void ssr_history_run(id<MTLTexture> next, id<MTLTexture> cur, id<MTLTexture> prev, id<MTLTexture> mv,
                            id<MTLTexture> z, id<MTLTexture> aux, const struct ssr_params *a)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = next;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:ssr_pipeline(4, next.pixelFormat, MTLPixelFormatInvalid)];
    [e setFragmentTexture:cur atIndex:0];
    [e setFragmentTexture:prev atIndex:1];
    [e setFragmentTexture:mv atIndex:2];
    [e setFragmentTexture:z atIndex:3];
    [e setFragmentTexture:aux atIndex:4];
    [e setFragmentBytes:a length:sizeof *a atIndex:0];
    ssr_reproj.alpha = view_proj.alpha, ssr_reproj.beta = view_proj.beta;
    [e setFragmentBytes:&ssr_reproj length:sizeof ssr_reproj atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// --- volumetric light and skin -----------------------------------------------------------
//
// Volumetric light (BL_FOG, fog_run): a thin haze lit by the map's own lights. The map's
// file has every light its compiler baked (bl_bsp.c), with its colour, falloff and spot
// cone; the brightest 24 that the camera's part of the map can see, put into view space
// with the world view's camera (view_rows), light the air along each pixel's view ray up
// to what the pixel shows: 16 steps offset by interleaved gradient noise, each adding
// what every light sends towards the camera there (Henyey-Greenstein, mostly forwards),
// at half resolution; then a depth-aware 3x3 filter. post_apply adds it, and dims what
// lies behind a little. Lights are not shadowed in the haze: a light beyond a wall
// (the map's tree says so) fades to 0.3 of its haze.
//
// Skin (BL_SSS, skin_run): light that enters skin comes out again a little way off, red
// furthest. The world view's skinned draws (characters) write into the reflection info
// the light on them alone, their shader run again with its colour texture read as white
// (d3d_shader_variant skin), marked with -1. Two passes blur that light, across then
// down, over a width in world units (so less with distance), by skin's measured profile
// (skin_profile: red wide, green and blue nearly sharp), keeping to the marked pixels at
// the same depth; the second multiplies
// it by the skin's own colour (the picture divided by the unblurred light), so the
// texture stays sharp, where that colour looks like skin (in YCbCr), and adds skin's
// shine from the map's lights (wetter on the lips, picked out by their colour; broken up
// by the texture's fine detail, dimmed in creases) and a little light at its edges, with
// normals from the depth smoothed over a world unit. With the shadows section's atlas it
// also lets light through thin parts lit from behind (skin_through, BL_SSS_THROUGH): the
// skin's thickness towards the light that casts the character's shadow is how far the
// point lies behind the nearest caster in the atlas, and red gets through the most.
// post_apply uses it for the marked pixels.

// post_apply's inputs (post_run): the world view, the reflections and their aux, the
// volumetric light, the scattered skin.
static id<MTLTexture> post_base, post_ssr, post_aux, post_fog, post_skin;
static id<MTLTexture> post_gi;  // the global illumination (gi_run)
static id<MTLTexture> rc_light;  // its light from what glows out of its sight (rc_run), made on frame rc_light_frame
static unsigned long rc_light_frame = ~0ul;

#define FOG_LIGHTS 24
struct fog_light { float pos[4], color[4], dir[4], att[4]; };  // see FL in fx_source
struct fx_params {
    float full[2], half[2];
    float p00, p11;
    float density, dist;   // fog: per world unit; how far to trace
    float steps, nlights;  // fog
    float width, strength; // skin: blur width (world units); how much of it to use
    float dir[2];          // skin: blur direction (1 0 or 0 1)
    float final, sheen;    // skin: the second pass (mixes in); strength of the shine (0 none)
    float through, pad;    // skin: strength of the light through thin parts (0 none; skin_through)
    float align[2];        // the shader's float4s below start on 16 bytes (fog_up: the depth's alpha, beta)
    // fog: the object shadows' views (fog_views) for up to 4 of its lights: each one's place in
    // frame_lights (-1 none) and its views' first slice; view to world rotation, as rows;
    // the views' size; this frame's offset of the steps (0 without the temporal scaler)
    float sidx[4], sslice[4];
    float srot[3][4];
    float sres, sframe, spad[2];
    // the night mist (mist_prepare): view to world, as rows; its density at the ground (0
    // none), how fast it thins upwards (units), the ground's height, the time (s); its colour;
    // the height map (wet_height):
    // its centre, half its span, 1 when drawn
    float mrot[3][4];
    float mist[4], mcol[4], mhm[4];
};
_Static_assert(offsetof(struct fx_params, sidx) % 16 == 0, "fx_params: the shader's float4s start on 16 bytes");

// The object shadows' views the haze is shadowed by this frame (pshadow_prepare), else nil.
static id<MTLTexture> fog_views;
static float fog_view_light[4], fog_view_slice[4], fog_view_rot[3][4];
static int fog_nviews, fog_view_res;

// Light through the windows of rooms (fog_windows): the map's window faces (their material
// named for a window or glass) with a ceiling over the room they face, read when the map
// opens (bl_shadow_note_map); each frame the nearest FOG_WINDOWS within FOG_WINDOW_REACH of
// the camera light the haze in a beam the window's shape, slanting in and down
// (FOG_WINDOW_SLANT), fading over FOG_WINDOW_FADE units. In view space for the haze: a
// corner and the window's two edges, its facing (into the room), the beam's way and
// colour. BL_FOG_WINDOWS (default 1) scales them, 0 none.
#define FOG_WINDOWS 8
#define FOG_WINDOW_REACH 1500.0f
#define FOG_WINDOW_SLANT 0.6f
#define FOG_WINDOW_FADE 260.0f
struct fog_window { float o[4], u[4], v[4], n[4], d[4], c[4]; };  // see FW in fx_source
struct map_window { float o[3], u[3], v[3], n[3], c[3], mid[3]; };
static os_unfair_lock windows_lock = OS_UNFAIR_LOCK_INIT;
static struct map_window *map_windows;
static int map_nwindows;
static float env_fog_windows = -1;

// The skin pass's light through thin parts: the characters' casters in the shadow atlas
// (shadow_draw), each with its light-space rows, and view space back to the world.
#define THROUGH_CASTERS 16
struct skin_through {
    float inv[3][4];  // view space to world, as rows
    float n, pad[3];  // casters
    struct { float x[4], y[4], z[4], rect[4], k[4]; } c[THROUGH_CASTERS];  // k.x: world units per unit of depth
};

static NSString *const fx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct FP { float2 full, hsize; float p00, p11, density, dist, steps, nlights, width, strength; float2 dir;\n"
     "            float final, sheen, through, pad; float2 align; float4 sidx, sslice; float4 srot[3]; float sres, sframe, spad0, spad1;\n"
     "            float4 mrot[3]; float4 mist, mcol, mhm; };\n"
     "struct TC { float4 x, y, z, rect, k; };\n"
     "struct TH { float4 inv[3]; float4 n; TC c[16]; };\n"
     // pos.w: range (0 none); color.w: spot's full cone (cosine); dir.w: its zero cone;
     // att.w: its exponent. Points have dir 0.
     "struct FL { float4 pos, color, dir, att; };\n"
     "struct FW { float4 o, u, v, n, d, c; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V fx_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     "static float ign(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))); }\n"
     // Whether light k's views (slice s0 on) see past the point r from the light (world
     // units): nothing nearer the light along that line, map or prop.
     "static bool fog_lit(constant FP &a, texture2d_array<float> views, float s0, float3 r) {\n"
     "    float d = length(r); float3 ar = abs(r);\n"
     "    int ax = ar.x >= ar.y && ar.x >= ar.z ? 0 : ar.y >= ar.z ? 1 : 2;\n"
     "    float3 q = ax == 0 ? r.yzx : ax == 1 ? r.zxy : r;\n"
     "    float s = q.z >= 0.0 ? 1.0 : -1.0;\n"
     "    float2 ndc = q.xy / (q.z * s);\n"
     "    int2 c = clamp(int2(float2(ndc.x * 0.5 + 0.5, 0.5 - 0.5 * ndc.y) * a.sres), int2(0), int2(a.sres) - 1);\n"
     "    float m = views.read(uint2(c), uint(s0) + uint(ax * 2) + (s < 0.0 ? 1u : 0u)).y;\n"
     "    return d <= m + 1.0 + 2.0 * d / a.sres; }\n"
     // The night mist at view-space point P: none under a roof (the height map, as the rain's
     // open sky), thinning upwards from the ground, in banks and gaps (two octaves of value
     // noise, about 650 units across) that drift on the wind.
     "static float mhash(float n) { return fract(sin(n) * 43758.5453); }\n"
     "static float vnoise3(float3 x) {\n"
     "    float3 p = floor(x), f = fract(x); f = f * f * (3.0 - 2.0 * f);\n"
     "    float n = p.x + p.y * 57.0 + p.z * 113.0;\n"
     "    return mix(mix(mix(mhash(n), mhash(n + 1.0), f.x), mix(mhash(n + 57.0), mhash(n + 58.0), f.x), f.y),\n"
     "               mix(mix(mhash(n + 113.0), mhash(n + 114.0), f.x), mix(mhash(n + 170.0), mhash(n + 171.0), f.x), f.y), f.z); }\n"
     "static float mist_at(constant FP &a, depth2d<float> hm, float3 P) {\n"
     "    float3 W = float3(dot(a.mrot[0].xyz, P), dot(a.mrot[1].xyz, P), dot(a.mrot[2].xyz, P)) +\n"
     "               float3(a.mrot[0].w, a.mrot[1].w, a.mrot[2].w);\n"
     "    float2 uv = float2(0.5 + 0.5 * (W.x - a.mhm.x) / a.mhm.z, 0.5 - 0.5 * (W.y - a.mhm.y) / a.mhm.z);\n"
     // Covered where most of five reads 24 units apart are: a roof, an awning, not the
     // head of a lamp or a wire.
     "    if (all(uv > 0.0) && all(uv < 1.0)) {\n"
     "        int2 res = int2(hm.get_width(), hm.get_height()), c = int2(uv * float2(res));\n"
     "        int o = int(12.0 * float(res.x) / (2.0 * a.mhm.z)), n = 0;\n"
     "        const int2 k[5] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };\n"
     "        for (int i = 0; i < 5; i++)\n"
     "            n += W.z < 16384.0 - hm.read(uint2(clamp(c + k[i] * o, int2(0), res - 1))) * 32768.0 - 8.0 ? 1 : 0;\n"
     "        if (n >= 4) return 0.0;\n"
     "    }\n"
     "    float3 q = W / 650.0 + a.mist.w * float3(0.045, 0.018, 0.006);\n"
     "    float nz = 0.65 * vnoise3(q) + 0.35 * vnoise3(q * 2.7 + 5.3);\n"
     "    return a.mist.x * exp(-max(W.z - a.mist.z, 0.0) / a.mist.y) * 1.6 * smoothstep(0.2, 0.75, nz); }\n"
     // The haze over the ray through ndc, to depth w (0 the sky); j: its steps' offset.
     "static float4 fog_at(float2 ndc, float w, float j, constant FP &a, constant FL *L, texture2d_array<float> views,\n"
     "                     constant FW *W, depth2d<float> hm) {\n"
     "    if (w <= 0.0) w = a.dist;\n"
     "    float3 ray = float3(ndc.x / a.p00, ndc.y / a.p11, 1.0);\n"
     "    float rl = length(ray), T = min(w, a.dist), dt = T / a.steps;\n"
     "    float3 vd = ray / rl, acc = 0.0;\n"
     "    const float g = 0.35, g1 = 1.0 - g * g, g2 = 1.0 + g * g;\n"
     "    int n = int(a.nlights), steps = min(int(a.steps), 16);\n"
     // How much of the view gets through the mist: none of it in the first 150 units, so
     // what is near stays clear, all of it from 600 on, so the distance fades.
     "    float tm = 1.0;\n"
     "    if (a.mist.x > 0.0)\n"
     "        for (int i = 0; i < steps; i++) {\n"
     "            float t = (float(i) + j) * dt;\n"
     "            tm *= exp(-mist_at(a, hm, ray * t) * smoothstep(150.0, 600.0, t * rl) * dt * rl);\n"
     "        }\n"
          // Each light only over the steps it reaches: inside its range, and where it could
          // still add a 4096th to the haze over the whole ray (the phase at its most).
     "    float most = 4096.0 * 3.2 * 1.5 * a.density * a.dist, rr = dot(ray, ray);\n"
     "    for (int k = 0; k < n; k++) {\n"
     "        float3 at = L[k].att.xyz;\n"
     "        float K = most * max(L[k].color.r, max(L[k].color.g, L[k].color.b)), r = 1e30;\n"
     "        if (at.z > 0.0) r = (-at.y + sqrt(max(at.y * at.y - 4.0 * at.z * (at.x - K), 0.0))) / (2.0 * at.z);\n"
     "        else if (at.y > 0.0) r = (K - at.x) / at.y;\n"
     "        if (L[k].pos.w > 0.0) r = min(r, L[k].pos.w);\n"
     "        float b = dot(ray, L[k].pos.xyz), c = dot(L[k].pos.xyz, L[k].pos.xyz) - r * r, h = b * b - rr * c;\n"
     "        if (h <= 0.0) continue;\n"
     "        h = sqrt(h);\n"
          // Steps of its own over the stretch it reaches (so a far lamp, whose stretch is
          // shorter than the ray's steps, is not hit by one step on some frames and none on
          // others): 24 for a light with shadow views, each dropped where the views see
          // something nearer the light (beams between the shadows of walls, pillars and
          // railings), 16 for the rest; weighted to the 16 steps' measure. Spaced evenly in
          // the angle the light sees them at, so close together where the ray passes near it
          // (the light just under a lamp's globe, whose haze grained with even steps), each
          // weighted by the stretch it stands for.
     "        int sv = -1;\n"
     "        for (int s = 0; s < 4; s++) if (int(a.sidx[s]) == k && a.sslice[s] >= 0.0) sv = s;\n"
     "        float ta = max((b - h) / rr, 0.0), tb = min((b + h) / rr, T);\n"
     "        if (tb <= ta) continue;\n"
     "        int ns = sv >= 0 ? 24 : 16;\n"
     "        float tc = b / rr, D = max(length(cross(ray, L[k].pos.xyz)) / rr, 1e-3);\n"
     "        float ea = atan((ta - tc) / D), es = (atan((tb - tc) / D) - ea) / float(ns);\n"
     "        for (int i = 0; i < ns; i++) {\n"
     "            float t = tc + D * tan(ea + (float(i) + j) * es);\n"
     "            float3 P = ray * t;\n"
     "            if (sv >= 0) {\n"
     "                float3 r = P - L[k].pos.xyz;\n"
     "                if (!fog_lit(a, views, a.sslice[sv], float3(dot(a.srot[0].xyz, r), dot(a.srot[1].xyz, r), dot(a.srot[2].xyz, r))))\n"
     "                    continue;\n"
     "            }\n"
     "            float3 v = L[k].pos.xyz - P;\n"
     "            float d2 = max(dot(v, v), 64.0), d = sqrt(d2);\n"
     "            float3 l = v / d;\n"
     "            float f = 1.0 / (L[k].att.x + L[k].att.y * d + L[k].att.z * d2);\n"
     "            if (L[k].pos.w > 0.0) { float x = d / L[k].pos.w; f *= saturate(1.0 - x * x * x * x); }\n"
     "            if (dot(L[k].dir.xyz, L[k].dir.xyz) > 0.25) {\n"
     "                float c = dot(-l, L[k].dir.xyz), inner = L[k].color.w, outer = L[k].dir.w;\n"
     "                if (c <= outer) continue;\n"
     "                if (c < inner) f *= (c - outer) / max(inner - outer, 1e-4);\n"
     "                if (L[k].att.w > 0.0 && L[k].att.w != 1.0) f *= pow(c, L[k].att.w);\n"
     "            }\n"
     "            float ph = g1 / pow(g2 - 2.0 * g * dot(l, vd), 1.5);\n"
     "            acc += L[k].color.rgb * (f * ph * es * ((t - tc) * (t - tc) + D * D) / D / dt);\n"
     "        }\n"
     "    }\n"
          // The windows' beams: 12 steps over the stretch of the ray in front of the window,
          // out to where its beam has faded to a fiftieth (as for the lights, so a far
          // window's beam does not flicker), weighted to the 16 steps' measure; each step
          // taken back along the beam to the window's plane, lit where that lands inside
          // the window (soft over 3 units at its edges).
     "    for (int k = 0; k < int(a.spad0); k++) {\n"
     "        float nd = dot(W[k].n.xyz, W[k].d.xyz), uu = dot(W[k].u.xyz, W[k].u.xyz), vv = dot(W[k].v.xyz, W[k].v.xyz);\n"
     "        float ph = g1 / pow(g2 - 2.0 * g * dot(-W[k].d.xyz, vd), 1.5);\n"
     "        float nr = dot(W[k].n.xyz, ray), no = dot(W[k].n.xyz, W[k].o.xyz), L = 4.0 * W[k].d.w * nd;\n"
     "        float ta = 0.0, tb = T;\n"
     "        if (abs(nr) > 1e-6) {\n"
     "            float x0 = no / nr, x1 = (no + L) / nr;\n"
     "            ta = max(min(x0, x1), 0.0), tb = min(max(x0, x1), T);\n"
     "        } else if (-no <= 0.0 || -no >= L) continue;\n"
     "        if (tb <= ta) continue;\n"
     "        float ts = (tb - ta) / 12.0;\n"
     "        for (int i = 0; i < 12; i++) {\n"
     "            float3 P = ray * (ta + (float(i) + j) * ts);\n"
     "            float t = dot(W[k].n.xyz, P - W[k].o.xyz);\n"
     "            if (t <= 0.0) continue;\n"
     "            float s = t / nd;\n"
     "            float3 q = P - W[k].d.xyz * s - W[k].o.xyz;\n"
     "            float x = dot(q, W[k].u.xyz) / uu, y = dot(q, W[k].v.xyz) / vv;\n"
     "            float e = saturate(min(min(x, 1.0 - x) * sqrt(uu), min(y, 1.0 - y) * sqrt(vv)) / 3.0);\n"
     "            acc += W[k].c.rgb * (e * ph * exp(-s / W[k].d.w) * ts / dt);\n"
     "        }\n"
     "    }\n"
          // Rolled off so that where the lights pile up the haze nears white without passing it.
     // The mist itself in the night's own dim light over what it hides.
     "    return float4(1.0 - exp(-acc * (a.density * dt * rl)) + a.mcol.rgb * (1.0 - tm),\n"
     "                  exp(-0.5 * a.density * rl * T) * tm); }\n"
     // A kernel (post_traces).
     "kernel void fog_scatter(texture2d<float> zt [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],\n"
     "                        constant FP &a [[buffer(0)]], constant FL *L [[buffer(1)]],\n"
     "                        texture2d_array<float> views [[texture(2)]], constant FW *W [[buffer(2)]],\n"
     "                        depth2d<float> hm [[texture(3)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(gid >= uint2(a.hsize))) return;\n"
     "    float2 ndc = float2((float(gid.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(gid.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    out.write(fog_at(ndc, zt.read(gid).x, fract(ign(float2(gid)) + a.sframe), a, L, views, W, hm), gid); }\n"
     "fragment float4 fog_blur(V in [[stage_in]], texture2d<float> ft [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                         constant FP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy), m = int2(a.hsize) - 1;\n"
     "    float w0 = zt.read(uint2(p)).x;\n"
     "    float4 s = 0.0; float ws = 0.0;\n"
     "    for (int y = -1; y <= 1; y++)\n"
     "        for (int x = -1; x <= 1; x++) {\n"
     "            uint2 q = uint2(clamp(p + int2(x, y), int2(0), m));\n"
     "            float w = zt.read(q).x;\n"
     "            float k = (x == 0 ? 2.0 : 1.0) * (y == 0 ? 2.0 : 1.0);\n"
     "            k *= w0 <= 0.0 && w <= 0.0 ? 1.0 : exp(-abs(w - w0) / max(w0, 1.0) * 20.0);\n"
     "            s += ft.read(q) * k, ws += k;\n"
     "        }\n"
     "    return s / ws; }\n"
     // The filtered haze to full resolution (a kernel, after fog_blur): the four
     // half-resolution texels around, each weighted by how close its depth is to this
     // pixel's (dt, the depth buffer), so the bright haze behind a thin lamp post does not
     // bleed onto its edge (which pixels did moved with each frame's jitter: a flickering
     // rim). Where none is within a tenth of its depth (a lamp's stem or a wire with only
     // the sky round it), the haze traced for this pixel itself.
     // align: the depth's alpha and beta (view_proj).
     "kernel void fog_up(texture2d<float> ft [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                   depth2d<float> dt [[texture(4)]], texture2d<float, access::write> out [[texture(5)]],\n"
     "                   constant FP &a [[buffer(0)]], constant FL *L [[buffer(1)]],\n"
     "                   texture2d_array<float> views [[texture(2)]], constant FW *W [[buffer(2)]],\n"
     "                   depth2d<float> hm [[texture(3)]], uint2 p [[thread_position_in_grid]]) {\n"
     "    if (any(p >= uint2(a.full))) return;\n"
     "    float d = dt.read(p);\n"
     "    float w = d >= 0.99999 || d <= 0.0 ? 1e6 : a.align.y / (d - a.align.x);\n"
     "    float2 h = (float2(p) + 0.5) * a.hsize / a.full - 0.5, t = fract(h);\n"
     "    int2 b = int2(floor(h)), hs = int2(a.hsize) - 1;\n"
     "    float4 sum = 0.0;\n"
     "    float ws = 0.0, best = 1e30;\n"
     "    for (int j = 0; j < 2; j++)\n"
     "        for (int i = 0; i < 2; i++) {\n"
     "            uint2 q = uint2(clamp(b + int2(i, j), int2(0), hs));\n"
     "            float zq = zt.read(q).x;\n"
     "            float dz = abs((zq <= 0.0 ? 1e6 : zq) - w) / w;\n"
     "            float wt = ((i ? t.x : 1.0 - t.x) * (j ? t.y : 1.0 - t.y) + 1e-3) * exp(-dz * 20.0);\n"
     "            sum += ft.read(q) * wt, ws += wt, best = min(best, dz);\n"
     "        }\n"
     "    if (best > 0.1) {\n"
     "        float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.full.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.full.y);\n"
     "        sum = fog_at(ndc, w >= 1e6 ? 0.0 : w, fract(ign(float2(p)) + a.sframe), a, L, views, W, hm), ws = 1.0;\n"
     "    }\n"
     "    out.write(sum / ws, p); }\n"
     // The skin's normals for its shine (half resolution): from view-space positions a
     // world unit apart, wide enough to span the model's flat faces, then smoothed.
     "static float3 hpos(constant FP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     "fragment float4 skin_normal(V in [[stage_in]], texture2d<float> zt [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                            constant FP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy);\n"
     "    float iw = info.read(uint2(min(p * 2, int2(a.full) - 1))).w;\n"
     "    float3 P = hpos(a, zt, p);\n"
     "    if (iw > -0.5 || iw < -1.5 || P.z <= 0.0) return 0.0;\n"
     "    int st = int(clamp(round(a.p00 * a.hsize.x * 0.5 / P.z), 1.0, 8.0));\n"
     "    float3 l = hpos(a, zt, p - int2(st, 0)), r = hpos(a, zt, p + int2(st, 0));\n"
     "    float3 u = hpos(a, zt, p - int2(0, st)), b = hpos(a, zt, p + int2(0, st));\n"
     "    float lim = 0.05 * P.z + 1.0;\n"
     "    float3 dx = abs(r.z - P.z) < lim && abs(l.z - P.z) < lim ? r - l : abs(r.z - P.z) < abs(l.z - P.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < lim && abs(u.z - P.z) < lim ? b - u : abs(b.z - P.z) < abs(u.z - P.z) ? b - P : P - u;\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     // How far the point lies behind its neighbours (a crease: beside the nose, under the
     // lips), 0..1 over half a world unit, in w as 1 + that.
     "    float cav = 0.0, cn = 0.0;\n"
     "    float3 q[4] = {l, r, u, b};\n"
     "    for (int i = 0; i < 4; i++)\n"
     "        if (abs(q[i].z - P.z) < lim) cav += P.z - q[i].z, cn += 1.0;\n"
     "    cav = cn > 0.0 ? saturate(cav / cn / 0.5) : 0.0;\n"
     "    return float4(dot(N, P) > 0.0 ? -N : N, 1.0 + cav); }\n"
     // How much a colour looks like skin, pale to dark, in YCbCr; blonde and red hair, more
     // yellow (lower Cb), are left out.
     "static float skin_tone(float3 c) {\n"
     "    float cb = 0.5 - 0.1687 * c.r - 0.3313 * c.g + 0.5 * c.b, cr = 0.5 + 0.5 * c.r - 0.4187 * c.g - 0.0813 * c.b;\n"
     "    return smoothstep(0.505, 0.53, cr) * (1.0 - smoothstep(0.68, 0.72, cr)) *\n"
     "           smoothstep(0.33, 0.37, cb) * (1.0 - smoothstep(0.50, 0.52, cb)); }\n"
     // Pass 1 (across) blurs the light alone (src: the reflection info); pass 2 (down)
     // blurs pass 1, then multiplies the blurred light by the skin's own colour (the
     // picture divided by its unblurred light), so the texture stays sharp.
     // Eyes: the eyeball's shape from depth (half resolution, from neighbours on the
     // eyeball too), a small catchlight from a light up and to the left of the camera, as
     // in film, the map's lights as tight highlights and a faint wet sheen. All scaled
     // by how lit the eye is (its own brightness, the white of an eye being about 0.6).
     "static float4 eye_shine(constant FP &a, texture2d<float> zt, texture2d<float> info, int2 p, float4 o,\n"
     "                        constant FL *L) {\n"
     "    int2 h = p / 2, fm = int2(a.full) - 1;\n"
     "    float3 P0 = hpos(a, zt, h);\n"
     "    if (P0.z <= 0.0) return o;\n"
     "    bool e[4]; float3 q[4];\n"
     "    for (int i = 0; i < 4; i++) {\n"
     "        int2 d = int2(i == 0 ? 1 : i == 1 ? -1 : 0, i == 2 ? 1 : i == 3 ? -1 : 0);\n"
     "        float w = info.read(uint2(clamp((h + d) * 2, int2(0), fm))).w;\n"
     "        q[i] = hpos(a, zt, h + d), e[i] = w < -2.5 && w > -3.5 && abs(q[i].z - P0.z) < 0.02 * P0.z + 0.5;\n"
     "    }\n"
     "    float3 dx = e[0] && e[1] ? q[0] - q[1] : e[0] ? q[0] - P0 : e[1] ? P0 - q[1] : float3(1.0, 0.0, 0.0);\n"
     "    float3 dy = e[2] && e[3] ? q[2] - q[3] : e[2] ? q[2] - P0 : e[3] ? P0 - q[3] : float3(0.0, 1.0, 0.0);\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.full.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.full.y);\n"
     "    float3 P = float3(ndc.x * P0.z / a.p00, ndc.y * P0.z / a.p11, P0.z), V = -normalize(P);\n"
     "    if (dot(N, V) < 0.0) N = -N;\n"
     "    const float3 lw = float3(0.2126, 0.7152, 0.0722);\n"
     "    float lit = clamp(dot(o.rgb, lw) / 0.6, 0.15, 1.5);\n"
     "    float3 lc = normalize(V + float3(-0.35, 0.45, 0.0));\n"
     "    float nc = saturate(dot(N, normalize(lc + V)));\n"
     "    float3 add = float3(1.0, 0.97, 0.92) * (pow(nc, 400.0) * 1.2 + pow(nc, 40.0) * 0.05);\n"
     "    float3 sp = 0.0; float E = 0.0;\n"
     "    for (int k = 0; k < int(a.nlights); k++) {\n"
     "        float3 v = L[k].pos.xyz - P;\n"
     "        float d2 = max(dot(v, v), 64.0), d = sqrt(d2);\n"
     "        float3 l = v / d;\n"
     "        float li = dot(L[k].color.rgb, lw) / (L[k].att.x + L[k].att.y * d + L[k].att.z * d2);\n"
     "        E += li;\n"
     "        float nh = saturate(dot(N, normalize(l + V)));\n"
     "        sp += L[k].color.rgb / max(dot(L[k].color.rgb, lw), 1e-4) * li * pow(nh, 300.0) * 2.0;\n"
     "    }\n"
     "    if (E > 1e-6) add += sp / E;\n"
     "    return float4(saturate(o.rgb + lit * add), o.a); }\n"
     // Skin's measured profile (d'Eon and Luebke 2007: six Gaussians, variances 0.0064 to
     // 7.41 mm^2, with their red, green and blue weights), each sample the profile's share
     // over its half width (tools: erf). One width is the profile's red spread, 1.18 mm,
     // so red reaches as far as before while green and blue stay nearly sharp; red's long
     // tail is the glow at the edges of lit skin.
     "constant float3 skin_profile[7] = {float3(0.47434, 0.83238, 0.93255), float3(0.12245, 0.07779, 0.03287),\n"
     "    float3(0.06125, 0.00518, 0.00068), float3(0.03535, 0.00053, 0.00016), float3(0.01997, 0.00019, 0.00002),\n"
     "    float3(0.01073, 0.00008, 0.0), float3(0.00562, 0.00003, 0.0)};\n"
     "fragment float4 skin_blur(V in [[stage_in]], texture2d<float> src [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                          texture2d<float> zt [[texture(2)]], texture2d<float> orig [[texture(3)]],\n"
     "                          texture2d<float> nt [[texture(4)]], texture2d<float> atlas [[texture(5)]],\n"
     "                          texture2d<float> alb [[texture(6)]],\n"
     "                          constant FP &a [[buffer(0)]], constant FL *L [[buffer(1)]], constant TH &th [[buffer(2)]]) {\n"
     "    int2 p = int2(in.pos.xy), m = int2(a.full) - 1;\n"
     "    float4 f = info.read(uint2(p)), c = src.read(uint2(p));\n"
     "    bool fin = a.final > 0.5;\n"
     "    if (f.w < -2.5 && f.w > -3.5) return fin ? eye_shine(a, zt, info, p, orig.read(uint2(p)), L) : c;\n"
     "    if (f.w > -0.5 || f.w < -1.5) return fin ? orig.read(uint2(p)) : c;\n"
     "    float w = zt.read(uint2(clamp(p / 2, int2(0), int2(a.hsize) - 1))).x;\n"
     "    float3 s = c.rgb * skin_profile[0], ws = skin_profile[0];\n"
     // Pixels for one width at this depth.
     "    float px = w > 0.0 ? a.width * (a.dir.x > 0.5 ? a.p00 * a.full.x : a.p11 * a.full.y) * 0.5 / w : 0.0;\n"
     "    if (px > 0.3) {\n"
     "        px = min(px, 12.0);\n"
     "        for (int i = -6; i <= 6; i++) {\n"
     "            if (i == 0) continue;\n"
     "            float x = float(i) * 0.5;\n"  // up to three widths either side
     "            int2 q = clamp(p + int2(round(a.dir * x * px)), int2(0), m);\n"
     "            float3 v = c.rgb;\n"
     "            float qw = info.read(uint2(q)).w;\n"
     "            float wq = zt.read(uint2(clamp(q / 2, int2(0), int2(a.hsize) - 1))).x;\n"
     "            if (qw < -0.5 && qw > -1.5 && abs(wq - w) < 0.03 * w + 2.0) v = src.read(uint2(q)).rgb;\n"
     "            float3 k = skin_profile[abs(i)];\n"
     "            s += v * k, ws += k;\n"
     "        }\n"
     "    }\n"
     "    s /= ws;\n"
     "    if (!fin) return float4(s, 1.0);\n"
     "    float4 o = orig.read(uint2(p));\n"
     // Light through thin parts lit from behind (ears, nostrils, fingers): how much of the
     // character lies between this point and the light that casts its shadow is how far
     // the point is behind the nearest caster there in the atlas (its alpha, 1 - depth).
     // Through that much skin, red gets furthest; the light is the map's lights on the side
     // facing away from them: those shining the way the shadow falls in full, the others at
     // half (the atlas measures only that way, but a part thin that way, an ear, a finger, is
     // thin from most sides).
     "    float3 tadd = 0.0;\n"
     "    constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "    float4 nn = nt.sample(ls, (float2(p) + 0.5) / a.full);\n"
     // Its own colour from the surfaces' colour (the light on it may be next to none).
     "    float3 al = alb.read(uint2(p)).rgb;\n"
     "    float tone = skin_tone(al);\n"
     "    if (a.through > 0.0 && th.n.x > 0.0 && nn.w > 0.5 && tone > 0.0 && f.w > -1.1) {\n"
     "        float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.full.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.full.y);\n"
     "        float4 Pv = float4(ndc.x * w / a.p00, ndc.y * w / a.p11, w, 1.0);\n"
     "        float4 W = float4(dot(th.inv[0], Pv), dot(th.inv[1], Pv), dot(th.inv[2], Pv), 1.0);\n"
     "        float thick = 1e9; float3 ldw = 0.0;\n"
     "        constexpr sampler ps(filter::nearest, address::clamp_to_edge);\n"
     "        for (int i = 0; i < int(th.n.x); i++) {\n"
     "            TC c = th.c[i];\n"
     "            float2 cl = float2(dot(c.x, W), dot(c.y, W));\n"
     "            if (any(abs(cl) > 1.0)) continue;\n"
     "            float2 uv = mix(c.rect.xy, c.rect.zw, float2(cl.x * 0.5 + 0.5, 0.5 - cl.y * 0.5));\n"
     "            float cov = atlas.sample(ps, uv).a;\n"
     "            if (cov <= 0.0) continue;\n"
     "            float t = (dot(c.z, W) - (1.0 - cov)) * c.k.x;\n"
     "            if (t > -1.0 && t < thick) thick = max(t, 0.0), ldw = -normalize(c.z.xyz);\n"
     "        }\n"
     "        if (thick < 4.0) {\n"
     "            float3 N = normalize(nn.xyz);\n"
     "            float3 lv = float3(th.inv[0].x, th.inv[1].x, th.inv[2].x) * ldw.x +\n"  // world to view: the transpose
     "                        float3(th.inv[0].y, th.inv[1].y, th.inv[2].y) * ldw.y +\n"
     "                        float3(th.inv[0].z, th.inv[1].z, th.inv[2].z) * ldw.z;\n"
     "            float3 lin = 0.0;\n"
     "            for (int k = 0; k < int(a.nlights); k++) {\n"
     "                float3 v = L[k].pos.xyz - Pv.xyz;\n"
     "                float d2 = max(dot(v, v), 64.0), d = sqrt(d2);\n"
     "                float3 l = v / d;\n"
     "                float e = 1.0 / (L[k].att.x + L[k].att.y * d + L[k].att.z * d2);\n"
     "                if (L[k].pos.w > 0.0) { float x = d / L[k].pos.w; e *= saturate(1.0 - x * x * x * x); }\n"
     "                if (dot(L[k].dir.xyz, L[k].dir.xyz) > 0.25) {\n"
     "                    float cs = dot(-l, L[k].dir.xyz), inner = L[k].color.w, outer = L[k].dir.w;\n"
     "                    if (cs <= outer) continue;\n"
     "                    if (cs < inner) e *= (cs - outer) / max(inner - outer, 1e-4);\n"
     "                }\n"
     "                float along = 0.5 + 0.5 * pow(saturate(dot(l, lv)), 8.0), behind = saturate(0.2 - dot(N, l));\n"
     "                lin += L[k].color.rgb * (e * along * behind);\n"
     "            }\n"
     // Through a world unit (an ear's rim is about half), red keeps a third.
     "            float3 T = exp(-thick / float3(0.9, 0.3, 0.18));\n"
     "            tadd = a.through * tone * al * T * pow(min(lin, float3(4.0)), float3(1.0 / 2.2));\n"
     "        }\n"
     "    }\n"
     "    if (max(max(f.r, f.g), f.b) < 0.02) return float4(saturate(o.rgb + tadd), o.a);\n"
     "    float3 albedo = clamp(o.rgb / max(f.rgb, 1e-3), 0.0, 4.0);\n"
     // Skin by its own colour, not the light on it.
     "    al = saturate(albedo);\n"
     "    tone = skin_tone(al);\n"
     "    float3 col = mix(o.rgb, saturate(albedo * s), a.strength * tone);\n"
     // The shine: skin's two specular lobes (broad and soft, narrower and brighter;
     // lips one tight wet one), Schlick's Fresnel from skin's 2.8% head on, lit by the
     // map's lights but as bright as the game's own light here (its share among them),
     // so it follows the game's lighting. Then a little light at the edges, where skin
     // turns away from the camera.
     "    if (a.sheen > 0.0 && nn.w > 0.5 && tone > 0.0 && f.w > -1.1) {\n"
     "        float3 N = normalize(nn.xyz);\n"
     "        float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.full.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.full.y);\n"
     "        float3 P = float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w), V = -normalize(P);\n"
     "        float cr = 0.5 + 0.5 * al.r - 0.4187 * al.g - 0.0813 * al.b;\n"
     "        float lips = smoothstep(0.60, 0.63, cr);\n"
     "        const float3 lw = float3(0.2126, 0.7152, 0.0722);\n"
     "        float3 sp = 0.0; float E = 0.0;\n"
     "        for (int k = 0; k < int(a.nlights); k++) {\n"
     "            float3 v = L[k].pos.xyz - P;\n"
     "            float d2 = max(dot(v, v), 64.0), d = sqrt(d2);\n"
     "            float3 l = v / d;\n"
     "            float e = 1.0 / (L[k].att.x + L[k].att.y * d + L[k].att.z * d2);\n"
     "            if (L[k].pos.w > 0.0) { float x = d / L[k].pos.w; e *= saturate(1.0 - x * x * x * x); }\n"
     "            if (dot(L[k].dir.xyz, L[k].dir.xyz) > 0.25) {\n"
     "                float cs = dot(-l, L[k].dir.xyz), inner = L[k].color.w, outer = L[k].dir.w;\n"
     "                if (cs <= outer) continue;\n"
     "                if (cs < inner) e *= (cs - outer) / max(inner - outer, 1e-4);\n"
     "            }\n"
     "            float li = dot(L[k].color.rgb, lw) * e;\n"
     "            E += li;\n"
     "            float ndl = saturate(dot(N, l));\n"
     "            if (ndl <= 0.0) continue;\n"
     "            float3 H = normalize(l + V);\n"
     "            float nh = saturate(dot(N, H)), vh = saturate(dot(V, H));\n"
     "            float F = 0.028 + 0.972 * pow(1.0 - vh, 5.0);\n"
     "            float lobe = mix(0.6 * pow(nh, 12.0) * 2.5 + 0.4 * pow(nh, 48.0) * 7.0, pow(nh, 128.0) * 17.0, lips);\n"
     "            sp += L[k].color.rgb / max(dot(L[k].color.rgb, lw), 1e-4) * (li * ndl * lobe * F);\n"
     "        }\n"
     "        float lum = dot(f.rgb, lw);\n"
     // Pores: the texture's own fine detail (its brightness against its neighbours'),
     // fixed to the skin, breaks the shine up; creases lose most of it.
     "        float ad = 0.0;\n"
     "        for (int i = 0; i < 4; i++) {\n"
     "            int2 q = clamp(p + int2(i == 0 ? 1 : i == 1 ? -1 : 0, i == 2 ? 1 : i == 3 ? -1 : 0), int2(0), m);\n"
     "            float4 fq = info.read(uint2(q));\n"
     "            ad += dot(clamp(orig.read(uint2(q)).rgb / max(fq.rgb, 1e-3), 0.0, 4.0), lw);\n"
     "        }\n"
     "        float pore = clamp(dot(albedo, lw) / max(ad * 0.25, 1e-3), 0.0, 2.0);\n"
     "        float crease = 1.0 - 0.8 * saturate(nn.w - 1.0);\n"
     "        float grain = mix(1.0, pore * pore, 0.6 * (1.0 - lips));\n"
     "        if (E > 1e-6) col += a.sheen * (1.0 + 2.0 * lips) * tone * lum * grain * crease * sp / E;\n"
     "        float rim = pow(1.0 - saturate(dot(N, V)), 3.0);\n"
     "        col += 0.12 * rim * tone * crease * al * s;\n"
     "    }\n"
     "    return float4(saturate(col + tadd), o.a); }\n";

// kind 0: fog_scatter, 1: fog_blur, 2: skin_blur, 3: skin_normal, 4: fog_blur again (for
// the normals).
static id<MTLLibrary> fx_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:fx_source options:nil error:&error];
        if (!lib) bl_fatal("volumetric light shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// Kind 0, the haze's trace, is a kernel (fog_trace); the others full-screen passes.
static id<MTLRenderPipelineState> fx_pipeline(int kind, MTLPixelFormat color)
{
    static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *cache;
    id<MTLLibrary> lib = fx_library();
    if (!cache) cache = [NSMutableDictionary new];
    NSString *key = [NSString stringWithFormat:@"%d/%lu", kind, (unsigned long)color];
    id<MTLRenderPipelineState> p = cache[key];
    if (p) return p;
    static NSString *const names[] = {@"", @"fog_blur", @"skin_blur", @"skin_normal", @"fog_blur"};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"fx_vs"];
    d.fragmentFunction = [lib newFunctionWithName:names[kind]];
    d.colorAttachments[0].pixelFormat = color;
    NSError *error = nil;
    p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("volumetric light pipeline: %s", error.localizedDescription.UTF8String);
    cache[key] = p;
    return p;
}

static struct skin_through through;  // skin_run's, for the skin passes
static id<MTLTexture> through_atlas;  // the shadow atlas when `through` has casters, else nil
static id<MTLTexture> through_albedo;  // and the surfaces' colour
static void fx_pass(int kind, id<MTLTexture> target, id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2,
                    id<MTLTexture> t3, id<MTLTexture> t4, const struct fx_params *a, const void *lights,
                    size_t lights_len)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    static const char *const stat_names[] = {"fog_scatter", "fog_blur", "skin_blur", "skin_normal", "skin_normal_blur"};
    BLRender *e = stat_render(rp, stat_names[kind]);
    [e setRenderPipelineState:fx_pipeline(kind, target.pixelFormat)];
    id<MTLTexture> t[5] = {t0, t1, t2, t3, t4};
    for (int i = 0; i < 5; i++) [e setFragmentTexture:t[i] ? t[i] : t0 atIndex:(NSUInteger)i];
    [e setFragmentBytes:a length:sizeof *a atIndex:0];
    if (lights) [e setFragmentBytes:lights length:lights_len atIndex:1];
    if (kind == 2) {
        [e setFragmentTexture:through_atlas ? through_atlas : t0 atIndex:5];
        [e setFragmentTexture:through_atlas ? through_albedo : t0 atIndex:6];
        [e setFragmentBytes:&through length:sizeof through atIndex:2];
    }
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// The map's brightest lights for this frame's camera, in view space (bl_bsp_lights once
// a frame, which also fades lights in and out): for the haze, the first FOG_LIGHTS, as
// bright as the camera sees them; and for the characters (char_lights), as bright as they
// are in this part of the map, so that a light the camera cannot see past a fitting (the
// bar's canopy, walking up to it) still lights the people under it. Their shine and
// contact shadows take the same first FOG_LIGHTS, their light with a direction
// (detail_bind) all CHAR_LIGHTS: picked by brightness at the camera, the lights on a
// character up ahead would drop out for ones behind it as the camera came closer.
#define CHAR_LIGHTS 64
static struct fog_light frame_lights[FOG_LIGHTS], char_lights[CHAR_LIGHTS];
static int frame_nlights, frame_nchar;
static float frame_cam[3], frame_wpos[CHAR_LIGHTS][3];  // frame_wpos: char_lights' in world space
static float frame_wvis[CHAR_LIGHTS];                     // and how much the camera sees each (bl_light vis)
static int frame_fixture[FOG_LIGHTS];                     // frame_lights' bl_light fixture
static int view_lights(void)
{
    if (view_lights_frame == frames) return frame_nlights;
    view_lights_frame = frames;
    // The camera's world position: the view rows are a rotation (orthonormal) and a shift.
    float *cam = frame_cam;
    for (int k = 0; k < 3; k++)
        cam[k] = -(view_rows[0][k] * view_rows[0][3] + view_rows[1][k] * view_rows[1][3] + view_rows[2][k] * view_rows[2][3]);
    struct bl_light l[CHAR_LIGHTS];
    int n = bl_bsp_lights(cam, l, CHAR_LIGHTS);
    struct fog_light fl[CHAR_LIGHTS];
    for (int i = 0; i < n; i++) {
        for (int r = 0; r < 3; r++) {
            fl[i].pos[r] = view_rows[r][0] * l[i].pos[0] + view_rows[r][1] * l[i].pos[1] + view_rows[r][2] * l[i].pos[2] +
                           view_rows[r][3];
            fl[i].dir[r] = l[i].spot ? view_rows[r][0] * l[i].dir[0] + view_rows[r][1] * l[i].dir[1] +
                                           view_rows[r][2] * l[i].dir[2]
                                     : 0;
            fl[i].color[r] = l[i].color[r] * l[i].vis;
            fl[i].att[r] = l[i].att[r];
        }
        fl[i].pos[3] = l[i].radius, fl[i].color[3] = l[i].inner, fl[i].dir[3] = l[i].outer, fl[i].att[3] = l[i].exponent;
        char_lights[i] = fl[i];
        memcpy(frame_wpos[i], l[i].pos, sizeof frame_wpos[i]);
        frame_wvis[i] = l[i].vis;
        for (int r = 0; r < 3; r++) char_lights[i].color[r] = l[i].color[r] * l[i].seen;
        if (i < FOG_LIGHTS) frame_lights[i] = fl[i], frame_fixture[i] = l[i].fixture;
    }
    frame_nchar = n;
    // BL_FOG_LIST=1: the haze's lights every 100 frames (where, how bright, spot, fixture).
    static int list = -1;
    if (list < 0) list = getenv("BL_FOG_LIST") != NULL;
    if (list && frames % 100 == 0)
        for (int i = 0; i < n && i < FOG_LIGHTS; i++)
            fprintf(stderr, "[fog] frame %lu light %d at %.0f %.0f %.0f, %.0f %.0f %.0f, spot %d, fixture %d, seen %.2f\n",
                    (unsigned long)frames, i, l[i].pos[0], l[i].pos[1], l[i].pos[2], l[i].color[0], l[i].color[1],
                    l[i].color[2], l[i].spot, l[i].fixture, l[i].vis);
    return frame_nlights = n < FOG_LIGHTS ? n : FOG_LIGHTS;
}

// The haze's trace into ao_texture 9, in post_traces' encoder (full: the back buffer's
// size); 0 when no light is near.
static struct fx_params fog_frame;

// The windows lighting the haze this frame (struct fog_window), nearest the camera first.
static int fog_windows(struct fog_window *out)
{
    if (env_fog_windows < 0) env_fog_windows = getenv("BL_FOG_WINDOWS") ? (float)atof(getenv("BL_FOG_WINDOWS")) : 1;
    if (env_fog_windows <= 0) return 0;
    int pick[FOG_WINDOWS], n = 0;
    float best[FOG_WINDOWS];
    os_unfair_lock_lock(&windows_lock);
    for (int i = 0; i < map_nwindows; i++) {
        const float *m = map_windows[i].mid;
        float dx = m[0] - frame_cam[0], dy = m[1] - frame_cam[1], dz = m[2] - frame_cam[2], d2 = dx * dx + dy * dy + dz * dz;
        if (d2 > FOG_WINDOW_REACH * FOG_WINDOW_REACH) continue;
        int j;
        if (n < FOG_WINDOWS) j = n++;
        else if (d2 >= best[FOG_WINDOWS - 1]) continue;
        else j = FOG_WINDOWS - 1;
        while (j > 0 && best[j - 1] > d2) pick[j] = pick[j - 1], best[j] = best[j - 1], j--;
        pick[j] = i, best[j] = d2;
    }
    for (int k = 0; k < n; k++) {
        const struct map_window *w = &map_windows[pick[k]];
        float d[3] = {w->n[0], w->n[1], w->n[2] - FOG_WINDOW_SLANT}, l = sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        for (int r = 0; r < 3; r++) {
            const float *R = view_rows[r];
            out[k].o[r] = R[0] * w->o[0] + R[1] * w->o[1] + R[2] * w->o[2] + R[3];
            out[k].u[r] = R[0] * w->u[0] + R[1] * w->u[1] + R[2] * w->u[2];
            out[k].v[r] = R[0] * w->v[0] + R[1] * w->v[1] + R[2] * w->v[2];
            out[k].n[r] = R[0] * w->n[0] + R[1] * w->n[1] + R[2] * w->n[2];
            out[k].d[r] = (R[0] * d[0] + R[1] * d[1] + R[2] * d[2]) / l;
            out[k].c[r] = w->c[r] * env_fog_windows;
        }
        out[k].o[3] = out[k].u[3] = out[k].v[3] = out[k].n[3] = out[k].c[3] = 0;
        out[k].d[3] = FOG_WINDOW_FADE;
    }
    os_unfair_lock_unlock(&windows_lock);
    return n;
}

// The night mist this frame (mist_prepare, after the rain's height map): 0 none.
static int mist_frame;
static struct { float rot[3][4], mist[4], col[4], hm[4]; } mist_now;
static int mist_prepare(void);
static id<MTLTexture> mist_heights(void);

// This frame's haze lights and windows, for fog_scatter and again for fog_up.
static struct fog_light fog_fl[FOG_LIGHTS];
static struct fog_window fog_win[FOG_WINDOWS];
static int fog_nfl, fog_nwin;

// The haze's lights, windows, shadow views and mist heights (fog_scatter's and fog_up's).
static void fog_bind(BLCompute *c)
{
    static id<MTLTexture> no_views, no_heights;  // 1x1 stand-ins, unread
    if (!no_views) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:1
                                                                                     height:1 mipmapped:NO];
        td.textureType = MTLTextureType2DArray;
        td.storageMode = MTLStorageModePrivate;
        no_views = [mtl newTextureWithDescriptor:td];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:1 height:1
                                                            mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        no_heights = [mtl newTextureWithDescriptor:td];
    }
    [c setTexture:fog_views ? fog_views : no_views atIndex:2];
    [c setTexture:mist_frame ? mist_heights() : no_heights atIndex:3];
    [c setBytes:fog_fl length:sizeof fog_fl[0] * (size_t)(fog_nfl ? fog_nfl : 1) atIndex:1];
    [c setBytes:fog_win length:sizeof fog_win[0] * (size_t)(fog_nwin ? fog_nwin : 1) atIndex:2];
}

static int fog_trace(BLCompute *c, id<MTLTexture> z, const float full[2])
{
    int n = env_fog ? view_lights() : 0;
    struct fog_window *win = fog_win;
    int nwin = env_fog ? fog_windows(win) : 0;
    if (!n && !nwin && !mist_frame) return 0;
    const float *cam = frame_cam;
    // A hidden fill (no lamp you can see there) lights no haze: its glow would hang in the
    // empty air (the spots high over sm_hub_1's crossings).
    struct fog_light *fl = fog_fl;
    memcpy(fl, frame_lights, sizeof fog_fl);
    fog_nfl = n, fog_nwin = nwin;
    for (int i = 0; i < n; i++)
        if (!frame_fixture[i]) fl[i].color[0] = fl[i].color[1] = fl[i].color[2] = 0;
    LOG_ONCE("[metal] volumetric light: %d lights, camera %g %g %g\n", n, cam[0], cam[1], cam[2]);
    struct fx_params a = {{full[0], full[1]}, {(float)z.width, (float)z.height}, view_proj.p00, view_proj.p11,
                          env_fog ? env_fog_density : 0, env_fog_dist, 16, (float)n};
    if (mist_frame) {
        memcpy(a.mrot, mist_now.rot, sizeof a.mrot), memcpy(a.mist, mist_now.mist, sizeof a.mist);
        memcpy(a.mcol, mist_now.col, sizeof a.mcol), memcpy(a.mhm, mist_now.hm, sizeof a.mhm);
    }
    // The shadowed lights, among the haze's first n.
    for (int s = 0; s < 4; s++) a.sidx[s] = -1, a.sslice[s] = -1;
    if (fog_views) {
        for (int s = 0; s < fog_nviews; s++)
            if (fog_view_light[s] < n) a.sidx[s] = fog_view_light[s], a.sslice[s] = fog_view_slice[s];
        memcpy(a.srot, fog_view_rot, sizeof a.srot);
        a.sres = (float)fog_view_res;
    }
    if (taa_pending) a.sframe = fmodf((float)(frames % 64) * 0.618034f, 1);
    a.spad[0] = (float)nwin;
    LOG_ONCE("[metal] volumetric light: %d windows' beams of %d in the map\n", nwin, map_nwindows);
    static id<MTLComputePipelineState> k;
    [c setComputePipelineState:kernel_of(fx_library(), @"fog_scatter", &k)];
    [c setTexture:z atIndex:0];
    fog_bind(c);
    [c setTexture:ao_texture(9, MTLPixelFormatRGBA16Float, z.width, z.height) atIndex:1];
    [c setBytes:&a length:sizeof a atIndex:0];
    [c dispatchAlongside:MTLSizeMake((z.width + 7) / 8, (z.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    fog_frame = a;
    return 1;
}

// After the trace: the haze filtered, then to full resolution (fog_up) into post_fog.
static void fog_run(id<MTLTexture> z, id<MTLTexture> depth, struct ssr_params *p)
{
    id<MTLTexture> raw = ao_texture(9, MTLPixelFormatRGBA16Float, z.width, z.height);
    id<MTLTexture> half = ao_texture(10, MTLPixelFormatRGBA16Float, z.width, z.height);
    fx_pass(1, half, raw, z, nil, nil, nil, &fog_frame, NULL, 0);
    struct fx_params a = fog_frame;
    a.align[0] = view_proj.alpha, a.align[1] = view_proj.beta;
    post_fog = ao_texture(29, MTLPixelFormatRGBA16Float, depth.width, depth.height);
    BLCompute *c = stat_compute("fog_up");
    static id<MTLComputePipelineState> k;
    [c setComputePipelineState:kernel_of(fx_library(), @"fog_up", &k)];
    [c setTexture:half atIndex:0];
    [c setTexture:z atIndex:1];
    [c setTexture:depth atIndex:4];
    [c setTexture:post_fog atIndex:5];
    [c setBytes:&a length:sizeof a atIndex:0];
    fog_bind(c);
    [c dispatchThreadgroups:MTLSizeMake((depth.width + 7) / 8, (depth.height + 7) / 8, 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c endEncoding];
    p->fog = 1;
}

// The characters' casters in the shadow atlas for the light through thin parts (struct
// skin_through): its cells with a caster's own orthographic rows (shadow_draw), each
// caster once, and the atlas; none without the shadows section's atlas.
static void skin_through(struct skin_through *t, id<MTLTexture> __strong *atlas)
{
    memset(t, 0, sizeof *t);
    *atlas = nil;
    if (!pcss_on()) return;
    // view_rows: world to view (x, y, depth), a rotation and a shift; back is the transpose.
    for (int c = 0; c < 3; c++) {
        t->inv[c][3] = 0;
        for (int k = 0; k < 3; k++) t->inv[c][k] = view_rows[k][c], t->inv[c][3] -= view_rows[k][c] * view_rows[k][3];
    }
    // A cell keeps its caster until another is drawn there, so one long gone may still hold
    // cells: with more casters than there is room for, those drawn last are taken.
    int cell[64], ncells = 0, n = 0;
    for (int i = 0; i < 64; i++) {
        const struct d3d_shadow_cell *c = &shadow_cells[i];
        if (c->k[2] < 0.5f || c->k[0] <= 0) continue;
        int dup = 0;
        for (int j = 0; j < ncells && !dup; j++) dup = !memcmp(shadow_cells[cell[j]].rect, c->rect, sizeof c->rect);
        if (!dup) cell[ncells++] = i;
    }
    while (ncells > THROUGH_CASTERS) {
        int old = 0;
        for (int j = 1; j < ncells; j++)
            if (shadow_cell_drawn[cell[j]] < shadow_cell_drawn[cell[old]]) old = j;
        memmove(cell + old, cell + old + 1, sizeof *cell * (size_t)(--ncells - old));
    }
    for (; n < ncells;) {
        int i = cell[n];
        const struct d3d_shadow_cell *c = &shadow_cells[i];
        memcpy(t->c[n].x, shadow_rows[i][0], 16), memcpy(t->c[n].y, shadow_rows[i][1], 16);
        memcpy(t->c[n].z, c->z, 16), memcpy(t->c[n].rect, c->rect, 16), memcpy(t->c[n].k, c->k, 16);
        n++;
    }
    t->n = (float)n;
    if (n) *atlas = texture_of(shadow_atlas);
}

static void skin_run(id<MTLTexture> color, id<MTLTexture> z, NSUInteger hw, NSUInteger hh, struct ssr_params *p)
{
    struct fx_params a = {{p->full[0], p->full[1]}, {(float)hw, (float)hh}, view_proj.p00, view_proj.p11};
    a.width = env_sss_width, a.strength = env_sss_strength < 0 ? 0 : env_sss_strength > 1 ? 1 : env_sss_strength;
    id<MTLTexture> info = info_texture(color);
    id<MTLTexture> across = ao_texture(11, MTLPixelFormatRGBA16Float, color.width, color.height);
    post_skin = ao_texture(12, MTLPixelFormatRGBA16Float, color.width, color.height);
    // Normals for the shine, half resolution, smoothed over the model's flat faces.
    id<MTLTexture> nraw = ao_texture(13, MTLPixelFormatRGBA16Float, hw, hh);
    id<MTLTexture> normals = ao_texture(14, MTLPixelFormatRGBA16Float, hw, hh);
    int n = env_sss_sheen > 0 || env_sss_through > 0 ? view_lights() : 0;
    a.nlights = (float)n, a.sheen = n && env_sss_sheen > 0 ? env_sss_sheen : 0;
    skin_through(&through, &through_atlas);
    if (albedo_frame != frames) through_atlas = nil, through.n = 0;
    through_albedo = through_atlas ? albedo_texture(color) : nil;
    a.through = n && through.n > 0 ? env_sss_through : 0;
    if (n) {  // (the light through thin parts needs them too)
        fx_pass(3, nraw, z, info, nil, nil, nil, &a, NULL, 0);
        fx_pass(4, normals, nraw, z, nil, nil, nil, &a, NULL, 0);
    }
    a.dir[0] = 1, a.dir[1] = 0, a.final = 0;
    fx_pass(2, across, info, info, z, post_base, normals, &a, char_lights, sizeof char_lights[0]);
    a.dir[0] = 0, a.dir[1] = 1, a.final = 1;
    fx_pass(2, post_skin, across, info, z, post_base, normals, &a, n ? char_lights : NULL,
            sizeof char_lights[0] * (size_t)(n ? n : 1));
    p->skin = env_sss_show ? 2 : 1;
}

// --- contact shadows -----------------------------------------------------------------------
//
// Part of BL_SHADOWS (BL_CONTACT, default on): the small, sharp shadows where a character
// or a prop touches a surface or itself, which the atlas and the object shadows are too
// coarse for. Bend Studio's screen-space shadows (bend_sss_gpu.h, Apache 2.0,
// Sony Interactive Entertainment 2023), at half resolution on the ambient occlusion's view
// depth: for each of the SSS_LIGHTS lights brightest at the camera (view_lights'
// char_lights), wavefronts of 64 pixels run along the screen's lines towards the light's
// point on the screen, share their depths, and each pixel takes the nearest of the next 60
// to the line from it to the light (in a depth space where every ray is parallel), 4 of
// them hard, the rest kept as 4 interleaved minimums and averaged, the last 8 fading.
// contact_bend_list is Bend's BuildDispatchList: up to 8 dispatches a light, around the
// light's point. Depth here is reversed (1 at the near plane, 0 at the far one and off
// the picture): d = (1 - alpha) - beta / w, as precise near as far.
//
// Who casts on whom: characters (marked in the reflection info, d3d_shader_variant skin)
// on anything and take them from anything; props (marked in the surfaces' colour,
// d3d_shader_variant albedo 2: bottles on a bar, chairs on a floor) on anything but
// themselves (each tagged, so a carved panel does not shade its own relief all over); the
// map not on itself, its own shadows being baked into its lightmaps. Hair takes none: on
// its layered cards they come out as specks. Then contact_run weighs each light's shadow
// by its share of all the lights on the pixel, filters the result like the occlusion and
// it is multiplied in at full resolution (contact_apply); BL_CONTACT_STRENGTH (0..1,
// default 0.5) is the most it darkens, BL_CONTACT=show shows it alone.

#define SSS_LIGHTS 4

// For each Bend dispatch (struct BP).
struct bend_params {
    float light[4];  // the light on the screen (half-resolution pixels), its depth, the side of the camera it is on
    int wave[2];     // the dispatch's first wavefront
    float half[2], full[2];
    float proj[2];   // 1 - alpha, beta
    float props, slice;
    float thickness, contrast;
    float threshold, pad[3];
};

// For the weighing (struct CP).
struct contact_params {
    float full[2], half[2];
    float p00, p11;
    float strength, nlights;
    float pick[SSS_LIGHTS];  // which of char_lights each slice is, -1 for none
};

static NSString *const contact_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "#define WAVE 64\n"
     "#define SAMPLES 60\n"
     "#define HARD 4\n"
     "#define FADE 8\n"
     "#define READS (SAMPLES / WAVE + 2)\n"
     "struct BP { float4 light; int2 wave; float2 hsize, full, proj; float props, slice, thickness, contrast,\n"
     "            threshold, pad1, pad2, pad3; };\n"
     "struct CP { float2 full, hsize; float p00, p11, strength, nlights; float4 pick; };\n"
     "struct FL { float4 pos, color, dir, att; };\n"  // struct fog_light
     // The reversed depth at a half-resolution pixel: 0 off the picture and where nothing is drawn.
     "static float rdepth(texture2d<float> zt, constant BP &a, int2 q) {\n"
     "    if (any(q < 0) || any(q >= int2(a.hsize))) return 0.0;\n"
     "    float w = zt.read(uint2(q)).x;\n"
     "    return w > 0.0 ? max(a.proj.x - a.proj.y / w, 0.0) : 0.0; }\n"
     // What a pixel casts on: 2 a character's (anything), its tag a prop's (all but that
     // prop), -1 the map's (characters only). A character's reflection info alpha is -1 or
     // -2; a prop's surfaces' colour alpha is its tag, 0.26 to 0.73.
     "static float caster(texture2d<float> info, texture2d<float> alb, constant BP &a, int2 q) {\n"
     "    if (any(q < 0) || any(q >= int2(a.hsize))) return -1.0;\n"
     "    uint2 f = uint2(min(q * 2, int2(a.full) - 1));\n"
     "    if (info.read(f).w < -0.5) return 2.0;\n"
     "    float t = alb.read(f).w;\n"
     "    return a.props > 0.5 && t > 0.25 && t < 0.75 ? t : -1.0; }\n"
     // Bend's WriteScreenSpaceShadow, with FarDepthValue 0, NearDepthValue 1, IgnoreEdgePixels
     // and BilinearSamplingOffsetMode off, no early out.
     "kernel void bend_main(texture2d<float> zt [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                      texture2d<float> alb [[texture(2)]],\n"
     "                      texture2d_array<float, access::write> out [[texture(3)]], constant BP &a [[buffer(0)]],\n"
     "                      uint3 gid [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {\n"
     "    threadgroup float depth_data[READS * WAVE], kind_data[READS * WAVE];\n"
     // ComputeWavefrontExtents
     "    int2 xy = int2(gid.yz) * WAVE + a.wave;\n"
     "    float2 light_xy = floor(a.light.xy) + 0.5, light_frac = a.light.xy - light_xy;\n"
     "    bool reverse = a.light.w > 0.0;\n"
     "    int2 sxy = int2(sign(float2(xy)));\n"
     "    bool horizontal = abs(xy.x + sxy.y) < abs(xy.y - sxy.x);\n"
     "    int2 axis = horizontal ? int2(sxy.y, 0) : int2(0, -sxy.x);\n"
     "    xy = axis * int(gid.x) + xy;\n"
     "    float2 xyf = float2(xy);\n"
     "    bool xmajor = abs(xyf.x) > abs(xyf.y);\n"
     "    float major = xmajor ? xyf.x : xyf.y;\n"
     "    float mstart = abs(major), mend = abs(major) - float(WAVE);\n"
     "    float mfrac = xmajor ? light_frac.x : light_frac.y;\n"
     "    mfrac = major > 0.0 ? -mfrac : mfrac;\n"
     "    float2 start = xyf + light_xy;\n"
     "    float2 end = mix(a.light.xy, start, (mend + mfrac) / (mstart + mfrac));\n"
     "    float2 delta = start - end;\n"
     "    float step = float(tid ^ (reverse ? 0u : uint(WAVE - 1)));\n"
     "    float2 pxy = mix(start, end, step / float(WAVE));\n"
     "    float pdist = mstart - step + mfrac;\n"
     // The depths, twice a pixel, across the ray's minor axis; an edge reads one.
     "    float direction = -a.light.w;\n"
     "    float sampling[READS], shadowing[READS], dist[READS], kind[READS], scale0 = 0.0;\n"
     "    int2 write_xy = int2(floor(pxy));\n"
     "    for (int i = 0; i < READS; i++) {\n"
     "        int2 rxy = int2(floor(pxy));\n"
     "        float minor = xmajor ? pxy.y : pxy.x;\n"
     "        int b = fract(minor) - 0.5 > 0.0 ? 1 : -1;\n"
     "        float d0 = rdepth(zt, a, rxy), d1 = rdepth(zt, a, rxy + (xmajor ? int2(0, b) : int2(b, 0)));\n"
     "        if (i == 0) scale0 = d0;\n"
     "        bool point = abs(d0 - d1) > d0 * a.threshold;\n"
     "        sampling[i] = d0;\n"
     "        shadowing[i] = point ? d0 : d0 - abs(d0 - d1);\n"
     "        dist[i] = pdist + float(WAVE * i) * direction;\n"
     "        kind[i] = caster(info, alb, a, rxy);\n"
     "        pxy += delta * direction;\n"
     "    }\n"
     // Into threadgroup memory, perspective corrected: there every light ray is parallel.
     "    for (int i = 0; i < READS; i++) {\n"
     "        float s = (shadowing[i] - a.light.z) / dist[i];\n"
     "        if (i != 0) s = dist[i] > 0.0 ? s : 1e10;\n"
     "        depth_data[i * WAVE + tid] = s, kind_data[i * WAVE + tid] = kind[i];\n"
     "    }\n"
     "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    if (any(write_xy < 0) || any(write_xy >= int2(a.hsize))) return;\n"
     "    uint2 wp = uint2(write_xy);\n"
     "    float iw = info.read(uint2(min(write_xy * 2, int2(a.full) - 1))).w;\n"
     "    if (scale0 <= 0.0 || (iw < -1.3 && iw > -1.5)) { out.write(float4(1.0), wp, uint(a.slice)); return; }\n"
     "    bool me = kind[0] > 1.5;\n"
     "    float tag = kind[0];\n"
     "    float start_depth = (sampling[0] - a.light.z) / dist[0];\n"
     "    float depth_scale = min(dist[0] + direction, 1.0 / a.thickness) * dist[0] / scale0;\n"
     "    start_depth = start_depth * depth_scale + 1.0;\n"
     "    int si = int(tid) + 1;\n"
     "    float hard = 1.0; float4 sv = 1.0;\n"
     "    for (int i = 0; i < SAMPLES; i++) {\n"
     "        float k = kind_data[si + i];\n"
     "        if (!(me || k > 1.5 || (k > 0.0 && abs(k - tag) > 0.002))) continue;\n"
     "        float dd = abs(start_depth - depth_data[si + i] * depth_scale);\n"
     "        if (i < HARD) hard = min(hard, dd);\n"
     "        else if (i < SAMPLES - FADE) sv[i & 3] = min(sv[i & 3], dd);\n"
     "        else sv[i & 3] = min(sv[i & 3], dd + float(i + 1 - (SAMPLES - FADE)) / float(FADE + 1) * 0.75);\n"
     "    }\n"
     "    sv = saturate(sv * a.contrast + (1.0 - a.contrast));\n"
     "    hard = saturate(hard * a.contrast + (1.0 - a.contrast));\n"
     "    out.write(float4(min(hard, dot(sv, 0.25))), wp, uint(a.slice)); }\n"
     // The weighing: each traced light's shadow by its share of all the lights on the pixel.
     "kernel void contact_main(texture2d<float> zt [[texture(0)]], texture2d_array<float> ss [[texture(1)]],\n"
     "                         texture2d<float, access::write> out [[texture(2)]],\n"
     "                         constant CP &a [[buffer(0)]], constant FL *L [[buffer(1)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(gid >= uint2(a.hsize))) return;\n"
     "    float w = zt.read(gid).x;\n"
     "    if (w <= 0.0) { out.write(float4(1.0), gid); return; }\n"
     "    float2 ndc = float2((float(gid.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(gid.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    float3 P = float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w);\n"
     "    const float3 lw = float3(0.2126, 0.7152, 0.0722);\n"
     "    float total = 0.0, occ = 0.0;\n"
     "    for (int k = 0; k < int(a.nlights); k++) {\n"
     "        float3 v = L[k].pos.xyz - P;\n"
     "        float d2 = max(dot(v, v), 64.0), d = sqrt(d2);\n"
     "        float e = 1.0 / (L[k].att.x + L[k].att.y * d + L[k].att.z * d2);\n"
     "        if (L[k].pos.w > 0.0) { float x = d / L[k].pos.w; e *= saturate(1.0 - x * x * x * x); }\n"
     "        if (dot(L[k].dir.xyz, L[k].dir.xyz) > 0.25) {\n"
     "            float cs = dot(-v / d, L[k].dir.xyz), inner = L[k].color.w, outer = L[k].dir.w;\n"
     "            if (cs <= outer) continue;\n"
     "            if (cs < inner) e *= (cs - outer) / max(inner - outer, 1e-4);\n"
     "        }\n"
     "        float li = dot(L[k].color.rgb, lw) * e;\n"
     "        total += li;\n"
     "        for (int j = 0; j < 4; j++)\n"
     "            if (int(a.pick[j]) == k) occ += li * (1.0 - ss.read(gid, uint(j)).x);\n"
     "    }\n"
     "    out.write(float4(total > 0.0 ? 1.0 - a.strength * occ / total : 1.0), gid); }\n";

static id<MTLLibrary> contact_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:contact_source options:nil error:&error];
        if (!lib) bl_fatal("contact shadow shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// Bend's BuildDispatchList: the dispatches (64 by count[1] by count[2] groups of 64) that
// cover a w by h picture with wavefronts running towards the light at `light` (a clip
// position); fills shader[4] (struct BP light) and returns how many.
struct bend_dispatch { int count[3], wave[2]; };
static int contact_bend_list(const float light[4], int w, int h, float shader[4], struct bend_dispatch out[8])
{
    enum { WAVE = 64 };
    int n = 0;
    float lw = light[3], limit = 0.000002f * WAVE;
    if (lw >= 0 && lw < limit) lw = limit;
    else if (lw < 0 && lw > -limit) lw = -limit;
    shader[0] = (light[0] / lw * 0.5f + 0.5f) * (float)w;
    shader[1] = (light[1] / lw * -0.5f + 0.5f) * (float)h;
    shader[2] = light[3] == 0 ? 0 : light[2] / light[3];
    shader[3] = light[3] > 0 ? 1 : -1;
    int lxy[2] = {(int)(shader[0] + 0.5f), (int)(shader[1] + 0.5f)};
    const int bb[4] = {0 - lxy[0], -(h - lxy[1]), w - lxy[0], -(0 - lxy[1])};
#define BMAX(a, b) ((a) > (b) ? (a) : (b))
#define BMIN(a, b) ((a) < (b) ? (a) : (b))
    for (int q = 0; q < 4; q++) {
        int vertical = q == 0 || q == 3;
        const int bounds[4] = {
            BMAX(0, ((q & 1) ? bb[0] : -bb[2])) / WAVE,
            BMAX(0, ((q & 2) ? bb[1] : -bb[3])) / WAVE,
            BMAX(0, (((q & 1) ? bb[2] : -bb[0]) + WAVE * (vertical ? 1 : 2) - 1)) / WAVE,
            BMAX(0, (((q & 2) ? bb[3] : -bb[1]) + WAVE * (vertical ? 2 : 1) - 1)) / WAVE,
        };
        if (bounds[2] - bounds[0] <= 0 || bounds[3] - bounds[1] <= 0) continue;
        int bias_x = q == 2 || q == 3, bias_y = q == 1 || q == 3;
        struct bend_dispatch *d = &out[n++];
        d->count[0] = WAVE, d->count[1] = bounds[2] - bounds[0], d->count[2] = bounds[3] - bounds[1];
        d->wave[0] = ((q & 1) ? bounds[0] : -bounds[2]) + bias_x;
        d->wave[1] = ((q & 2) ? -bounds[3] : bounds[1]) + bias_y;
        int axis_delta = bb[0] - bb[1];
        if (q == 1) axis_delta = bb[2] + bb[1];
        if (q == 2) axis_delta = -bb[0] - bb[3];
        if (q == 3) axis_delta = -bb[2] + bb[3];
        axis_delta = (axis_delta + WAVE - 1) / WAVE;
        if (axis_delta <= 0) continue;
        struct bend_dispatch *d2 = &out[n++];
        *d2 = *d;
        if (q == 0) {
            d2->count[2] = BMIN(d->count[2], axis_delta);
            d->count[2] -= d2->count[2];
            d2->wave[1] = d->wave[1] + d->count[2];
            d2->wave[0]--, d2->count[1]++;
        }
        if (q == 1) {
            d2->count[1] = BMIN(d->count[1], axis_delta);
            d->count[1] -= d2->count[1];
            d2->wave[0] = d->wave[0] + d->count[1];
            d2->count[2]++;
        }
        if (q == 2) {
            d2->count[1] = BMIN(d->count[1], axis_delta);
            d->count[1] -= d2->count[1];
            d->wave[0] += d2->count[1];
            d2->count[2]++, d2->wave[1]--;
        }
        if (q == 3) {
            d2->count[2] = BMIN(d->count[2], axis_delta);
            d->count[2] -= d2->count[2];
            d->wave[1] += d2->count[2];
            d2->count[1]++;
        }
        if (d2->count[1] <= 0 || d2->count[2] <= 0) *d2 = out[--n];
        if (d->count[1] <= 0 || d->count[2] <= 0) *d = out[--n];
    }
#undef BMAX
#undef BMIN
    for (int i = 0; i < n; i++) out[i].wave[0] *= WAVE, out[i].wave[1] *= WAVE;
    return n;
}

static struct ao_params contact_result_params;
static struct contact_params contact_frame;

// Each light's shadow, a slice each, half resolution.
static id<MTLTexture> contact_slices(NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t;
    if (!t || t.width != w || t.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                      width:w height:h mipmapped:NO];
        td.textureType = MTLTextureType2DArray;
        td.arrayLength = SSS_LIGHTS;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        t = [mtl newTextureWithDescriptor:td];
    }
    return t;
}

// The traces into contact_slices, in post_traces' encoder, from the half-resolution view
// depth z (ao_pass kind 0) and its parameters; 0 when no light is near.
static int contact_trace(BLCompute *e, id<MTLTexture> color, id<MTLTexture> z, const struct ao_params *ap)
{
    int n = view_lights();
    if (!n) return 0;
    // The lights: the brightest at the camera (the view's origin), as the characters see them.
    int pick[SSS_LIGHTS], ns = 0;
    float best[SSS_LIGHTS];
    for (int i = 0; i < n; i++) {
        const float *p = char_lights[i].pos, *c = char_lights[i].color, *t = char_lights[i].att;
        float d2 = p[0] * p[0] + p[1] * p[1] + p[2] * p[2], d = sqrtf(d2);
        float score = (0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]) / (t[0] + t[1] * d + t[2] * d2 + 1);
        if (score <= 0) continue;
        int j = ns < SSS_LIGHTS ? ns++ : SSS_LIGHTS;
        if (j == SSS_LIGHTS && score <= best[SSS_LIGHTS - 1]) continue;
        if (j == SSS_LIGHTS) j = SSS_LIGHTS - 1;
        while (j > 0 && best[j - 1] < score) pick[j] = pick[j - 1], best[j] = best[j - 1], j--;
        pick[j] = i, best[j] = score;
    }
    if (!ns) return 0;
    struct contact_params c = {{ap->full[0], ap->full[1]}, {ap->half[0], ap->half[1]}, ap->p00, ap->p11,
                               env_contact_strength, (float)n, {-1, -1, -1, -1}};
    static id<MTLComputePipelineState> k;
    [e setComputePipelineState:kernel_of(contact_library(), @"bend_main", &k)];
    [e setTexture:z atIndex:0];
    [e setTexture:info_texture(color) atIndex:1];
    [e setTexture:albedo_frame == frames ? albedo_texture(color) : info_texture(color) atIndex:2];
    [e setTexture:contact_slices(z.width, z.height) atIndex:3];
    for (int s = 0; s < ns; s++) {
        const float *p = char_lights[pick[s]].pos;
        float clip[4] = {p[0] * view_proj.p00, p[1] * view_proj.p11, (1 - view_proj.alpha) * p[2] - view_proj.beta, p[2]};
        struct bend_params b = {{0}, {0}, {ap->half[0], ap->half[1]}, {ap->full[0], ap->full[1]},
                                {1 - view_proj.alpha, view_proj.beta}, albedo_frame == frames, (float)s,
                                0.005f, 4, 0.02f};
        struct bend_dispatch list[8];
        int nd = contact_bend_list(clip, (int)z.width, (int)z.height, b.light, list);
        for (int i = 0; i < nd; i++) {
            b.wave[0] = list[i].wave[0], b.wave[1] = list[i].wave[1];
            [e setBytes:&b length:sizeof b atIndex:0];
            [e dispatchAlongside:MTLSizeMake((NSUInteger)list[i].count[0], (NSUInteger)list[i].count[1],
                                             (NSUInteger)list[i].count[2])
                threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        }
        c.pick[s] = (float)pick[s];
    }
    contact_frame = c;
    return 1;
}

// After the traces: the lights weighed into ao_texture 15, then the occlusion's
// depth-aware filter and upsample, then its multiply at full strength.
static void contact_run(id<MTLTexture> z, id<MTLTexture> depth, const struct ao_params *ap)
{
    NSUInteger hw = z.width, hh = z.height;
    id<MTLTexture> raw = ao_texture(15, MTLPixelFormatR16Float, hw, hh);
    BLCompute *e = stat_compute("contact_weigh");
    static id<MTLComputePipelineState> k;
    [e setComputePipelineState:kernel_of(contact_library(), @"contact_main", &k)];
    [e setTexture:z atIndex:0];
    [e setTexture:contact_slices(hw, hh) atIndex:1];
    [e setTexture:raw atIndex:2];
    [e setBytes:&contact_frame length:sizeof contact_frame atIndex:0];
    [e setBytes:char_lights length:sizeof char_lights[0] * (size_t)contact_frame.nlights atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    id<MTLTexture> soft = ao_texture(16, MTLPixelFormatRG32Float, hw, hh);
    ao_pass(2, soft, raw, z, ap);
    id<MTLTexture> full = ao_texture(24, MTLPixelFormatR8Unorm, depth.width, depth.height);
    ao_pass(7, full, soft, depth, ap);
    contact_result = full, contact_result_params = *ap;
    contact_result_params.strength = 1, contact_result_params.glow = 0, contact_result_params.power = 1;
}

// Called by pass() for a new pass on the back buffer, after ao_apply.
static void contact_apply(BLRender *e, id<MTLTexture> color, int has_depth)
{
    MTLPixelFormat df = has_depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
    [e setRenderPipelineState:ao_pipeline(env_contact_show ? 4 : 3, color.pixelFormat, df)];
    static id<MTLDepthStencilState> none;
    if (!none) none = [mtl newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    [e setDepthStencilState:none];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, color.width, color.height, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, color.width, color.height}];
    [e setFragmentTexture:contact_result atIndex:0];
    [e setFragmentBytes:&contact_result_params length:sizeof contact_result_params atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    contact_result = nil;
}

// --- object shadows ------------------------------------------------------------------------
//
// Part of BL_SHADOWS (BL_PROP_SHADOWS, default on): the shadows the map's lights cast from
// its static props, which the 2004 lightmaps hold only blurred and faint (the map compiler
// cast them from collision models and boxes, a luxel 16 units across). The casters are
// the map's own surfaces and its static props, each by its visible mesh
// (bl_props_load_visible), in world space, read when the map opens (bl_shadow_note_map).
// For each of the first PSHADOW_LIGHTS lights in view_lights' list, six views round the
// light (env_pshadow_res texels across, slices of one array texture) hold two distances a
// texel: to the nearest of the map's surfaces (red) and to the nearest of those and the
// props (green). They are drawn once per light and kept while it stays in the list, at
// most one light's a frame. A pixel is in an object's shadow where the light reaches it
// past the map's surfaces but not past the props; the map's shadows on itself are baked
// in already. Prop faces nearer the light than BL_PROP_SHADOWS_NEAR are left out: the
// light's own fitting. At half resolution after the occlusion's view depth, each such
// light's share of all the lights on the pixel (as the contact shadows weigh them, times
// how the surface faces it) is taken off, filtered like the occlusion and multiplied in at
// full resolution (pshadow_apply); bright pixels (lamps) are left alone.
// The edges are soft as a light BL_PROP_SHADOWS_SOFT units across casts them: the further the
// pixel from the prop shading it, the wider the blur (found from the props' distances round it).
// BL_PROP_SHADOWS_STRENGTH (0..1, default 0.5) is the most it darkens, BL_PROP_SHADOWS=show
// shows it alone. Not yet: moving props, characters as casters, flickering lights.

#define PSHADOW_LIGHTS 4

// The map's casters, from bl_shadow_note_map's thread: 9 floats a triangle, the map's
// surfaces' then the props'; and each prop triangle's prop.
static os_unfair_lock pshadow_lock = OS_UNFAIR_LOCK_INIT;
static float *pshadow_new;
static int *pshadow_new_owner;
static long pshadow_new_world, pshadow_new_props;
static int pshadow_new_note;  // the bl_shadow_note_map call they are from
static atomic_int pshadow_notes;
// The world's own faces (not brush entities: doors move) that stop light: not nodraw,
// hint, skip, sky or see-through faces, nor displacements whose surface could not be read.
static int pshadow_face(const struct bl_bsp_world *w, const struct bl_bsp_face *f)
{
    return f->model == 0 && f->texinfo >= 0 && (f->disp < 0 || f->dside) && f->count >= 3 &&
           !(w->texinfo[f->texinfo].flags & (0x4 | 0x10 | 0x80 | 0x100 | 0x200));
}

// Called by bl_bsp when a map opens: its surfaces as triangles now (w is not kept), its
// props on a thread of their own (their models are read from the game's files).
// Whether there is a ceiling over p: solid within 400 units above it that is not the sky
// (a face drawn with the sky, facing down, just where the solid starts over p).
static int windows_roofed(const struct bl_bsp_world *w, const float p[3])
{
    if (!bl_bsp_world_open(w, p)) return 0;
    float top = 0;
    for (int h = 16; h <= 400 && !top; h += 8) {
        float q[3] = {p[0], p[1], p[2] + (float)h};
        if (!bl_bsp_world_open(w, q)) top = q[2];
    }
    if (!top) return 0;
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        if (f->texinfo < 0 || !(w->texinfo[f->texinfo].flags & 0x4) || f->normal[2] > -0.5f || f->count < 3) continue;
        float z = (f->dist - f->normal[0] * p[0] - f->normal[1] * p[1]) / f->normal[2];
        if (fabsf(z - top) > 24) continue;
        // Inside its outline seen from above: on the same side of every edge, either way round.
        int pos = 1, neg = 1;
        for (int c = 0; c < f->count; c++) {
            const float *a = w->verts[w->index[f->first + c]], *b = w->verts[w->index[f->first + (c + 1) % f->count]];
            float cr = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
            pos &= cr >= -0.5f, neg &= cr <= 0.5f;
        }
        if (pos || neg) return 0;
    }
    return 1;
}

// The map's windows for the haze (struct map_window): faces whose material names a window
// ("wndw", "window") or glass, standing upright, with a ceiling (not the sky) over the room
// they face both just in front and 120 units in (a shop's awning over the street is not a
// room). Colour: a cool night light, tinted half by the material's own mean colour and
// brighter for a brighter one.
static void windows_note_map(const struct bl_bsp_world *w)
{
    struct map_window *list = malloc(sizeof *list * (size_t)(w->nfaces + 1));
    int n = 0;
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        if (f->texinfo < 0 || f->count < 3 || f->disp >= 0 || fabsf(f->normal[2]) > 0.3f) continue;
        const struct bl_bsp_texinfo *ti = &w->texinfo[f->texinfo];
        if (ti->flags & (0x4 | 0x80 | 0x200) || ti->texdata < 0 || ti->texdata >= w->ntexdata) continue;
        char name[128];
        const char *src = w->texdata[ti->texdata].name;
        int k = 0;
        for (; src[k] && k < 127; k++) name[k] = (char)tolower((unsigned char)src[k]);
        name[k] = 0;
        if (!strstr(name, "wndw") && !strstr(name, "window") && !strstr(name, "glass")) continue;
        const float *nn = f->normal;
        float u[3] = {-nn[1], nn[0], 0}, ul = sqrtf(u[0] * u[0] + u[1] * u[1]);
        u[0] /= ul, u[1] /= ul;
        float v[3] = {nn[1] * u[2] - nn[2] * u[1], nn[2] * u[0] - nn[0] * u[2], nn[0] * u[1] - nn[1] * u[0]};
        if (v[2] < 0) v[0] = -v[0], v[1] = -v[1], v[2] = -v[2];
        float lo[2] = {1e30f, 1e30f}, hi[2] = {-1e30f, -1e30f}, c0[3];
        for (int c = 0; c < f->count; c++) {
            const float *p = w->verts[w->index[f->first + c]];
            float q[3] = {p[0] + f->origin[0], p[1] + f->origin[1], p[2] + f->origin[2]};
            if (!c) memcpy(c0, q, sizeof c0);
            float a = q[0] * u[0] + q[1] * u[1] + q[2] * u[2], b = q[0] * v[0] + q[1] * v[1] + q[2] * v[2];
            lo[0] = fminf(lo[0], a), hi[0] = fmaxf(hi[0], a), lo[1] = fminf(lo[1], b), hi[1] = fmaxf(hi[1], b);
        }
        if (hi[0] - lo[0] < 8 || hi[1] - lo[1] < 8) continue;
        struct map_window *m = &list[n];
        float a0 = c0[0] * u[0] + c0[1] * u[1] + c0[2] * u[2], b0 = c0[0] * v[0] + c0[1] * v[1] + c0[2] * v[2];
        for (int r = 0; r < 3; r++) {
            m->o[r] = c0[r] + u[r] * (lo[0] - a0) + v[r] * (lo[1] - b0);
            m->u[r] = u[r] * (hi[0] - lo[0]), m->v[r] = v[r] * (hi[1] - lo[1]), m->n[r] = nn[r];
            m->mid[r] = m->o[r] + 0.5f * (m->u[r] + m->v[r]);
        }
        float p[3] = {m->mid[0] + nn[0] * 16, m->mid[1] + nn[1] * 16, m->mid[2] + nn[2] * 16};
        float p2[3] = {m->mid[0] + nn[0] * 120, m->mid[1] + nn[1] * 120, m->mid[2] + nn[2] * 120};
        if (!windows_roofed(w, p) || !windows_roofed(w, p2)) continue;
        const float *rf = w->texdata[ti->texdata].reflectivity;
        float lum = 0.2126f * rf[0] + 0.7152f * rf[1] + 0.0722f * rf[2];
        float b = fminf(fmaxf(lum / 0.25f, 0.3f), 1.5f), moon[3] = {0.55f, 0.65f, 0.85f};
        for (int r = 0; r < 3; r++) m->c[r] = 1.6f * b * (0.5f * moon[r] + 0.5f * (lum > 0.001f ? rf[r] / lum * 0.7f : moon[r]));
        n++;
    }
    os_unfair_lock_lock(&windows_lock);
    free(map_windows);
    map_windows = list, map_nwindows = n;
    os_unfair_lock_unlock(&windows_lock);
    fprintf(stderr, "[metal] volumetric light: %d windows into rooms in %s\n", n, w->name);
}

void bl_shadow_note_map(const struct bl_bsp_world *w, const char *host_path)
{
    wet_note_map(host_path);
    windows_note_map(w);
    mtl4_drop_unused();  // the map before's textures, as the game lets go of them
    long n = 0;
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        if (pshadow_face(w, f)) n += f->dside ? 2L * (f->dside - 1) * (f->dside - 1) : f->count - 2;
    }
    float *t = malloc(sizeof(float) * 9 * (size_t)(n + 1));
    long k = 0;
    for (int i = 0; i < w->nfaces; i++) {
        const struct bl_bsp_face *f = &w->faces[i];
        if (!pshadow_face(w, f)) continue;
        int d = f->dside;
        if (d)
            for (int r = 0; r + 1 < d; r++)
                for (int c = 0; c + 1 < d; c++) {
                    int a = f->dfirst + r * d + c, q[2][3] = {{a, a + d, a + d + 1}, {a, a + d + 1, a + 1}};
                    for (int h = 0; h < 2; h++, k++)
                        for (int v = 0; v < 3; v++) memcpy(t + 9 * k + 3 * v, w->dverts[q[h][v]].pos, 12);
                }
        else
            for (int c = 1; c + 1 < f->count; c++, k++) {
                memcpy(t + 9 * k, w->verts[w->index[f->first]], 12);
                memcpy(t + 9 * k + 3, w->verts[w->index[f->first + c]], 12);
                memcpy(t + 9 * k + 6, w->verts[w->index[f->first + c + 1]], 12);
            }
    }
    int note = atomic_fetch_add(&pshadow_notes, 1) + 1;
    char *path = strdup(host_path);
    long size = 0;
    const uint8_t *d = bl_map_file(host_path, &size);
    if (size <= 1032) bl_map_file_done(d), d = NULL;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char err[128] = "not read";
        struct bl_props *p = d ? bl_props_load_visible(path, d, size, err, sizeof err) : NULL;
        long np = p ? p->ntris : 0;
        float *all = realloc(t, sizeof(float) * 9 * (size_t)(k + np + 1));
        int *owner = malloc(sizeof(int) * (size_t)(np + 1));
        if (np) memcpy(all + 9 * k, p->tris, sizeof(float) * 9 * (size_t)np), memcpy(owner, p->owner, sizeof(int) * (size_t)np);
        if (p)
            fprintf(stderr, "[metal] object shadows: %ld map triangles, %ld from %d props (%d by mesh)\n", k, np, p->nfound,
                    p->nmesh);
        else
            fprintf(stderr, "[metal] object shadows: %ld map triangles, props: %s\n", k, err);
        os_unfair_lock_lock(&pshadow_lock);
        if (note == atomic_load(&pshadow_notes)) {
            free(pshadow_new), free(pshadow_new_owner);
            pshadow_new = all, pshadow_new_owner = owner, pshadow_new_world = k, pshadow_new_props = np;
            pshadow_new_note = note;
            all = NULL, owner = NULL;
        }
        os_unfair_lock_unlock(&pshadow_lock);
        free(all), free(owner), free(path);
        bl_map_file_done(d);
        bl_props_free(p);
    });
}

// What the renderer holds: the casters (and each prop triangle's prop, and each prop's
// bounds), the lights' views (6 slices a light) and which light each set of views is of.
static id<MTLBuffer> pshadow_mesh, pshadow_owner;
static long pshadow_world, pshadow_props;
static float (*pshadow_box)[6];
static int pshadow_nbox;
static id<MTLTexture> pshadow_views;
static struct { float pos[3]; int valid; } pshadow_slot[PSHADOW_LIGHTS];

static int pshadow_held_note;  // the map pshadow_mesh is of (pshadow_notes' count)

static int pshadow_on(void) { return env_shadows && env_pshadow; }

// The newest casters, once read; 1 when there are any for the open map. While a new map's
// are still being read, there are none: the last map's must not cast shadows on this one.
static int pshadow_ready(void)
{
    os_unfair_lock_lock(&pshadow_lock);
    float *t = pshadow_new;
    int *owner = pshadow_new_owner;
    long nw = pshadow_new_world, np = pshadow_new_props;
    if (t) pshadow_held_note = pshadow_new_note;
    pshadow_new = NULL, pshadow_new_owner = NULL;
    os_unfair_lock_unlock(&pshadow_lock);
    if (t) {
        pshadow_mesh = nw + np ? [mtl newBufferWithBytes:t length:sizeof(float) * 9 * (size_t)(nw + np)
                                                 options:MTLResourceStorageModeShared]
                               : nil;
        pshadow_owner = [mtl newBufferWithBytes:owner length:sizeof(int) * (size_t)(np + 1) options:MTLResourceStorageModeShared];
        pshadow_world = nw, pshadow_props = np;
        pshadow_nbox = 0;
        for (long i = 0; i < np; i++)
            if (owner[i] >= pshadow_nbox) pshadow_nbox = owner[i] + 1;
        free(pshadow_box);
        pshadow_box = malloc(sizeof *pshadow_box * (size_t)(pshadow_nbox + 1));
        for (int b = 0; b < pshadow_nbox; b++)
            for (int k = 0; k < 3; k++) pshadow_box[b][k] = 1e30f, pshadow_box[b][k + 3] = -1e30f;
        for (long i = 0; i < np; i++)
            for (int v = 0; v < 3; v++)
                for (int k = 0; k < 3; k++) {
                    float x = t[9 * (nw + i) + 3 * v + k];
                    float *b = pshadow_box[owner[i]];
                    b[k] = fminf(b[k], x), b[k + 3] = fmaxf(b[k + 3], x);
                }
        memset(pshadow_slot, 0, sizeof pshadow_slot);
        free(t), free(owner);
    }
    return pshadow_mesh != nil && pshadow_props > 0 && pshadow_held_note == atomic_load(&pshadow_notes);
}

// light: position, near; face: axis, sign; skip: props left out (the light's own fittings,
// -1 none); world: the map's triangles before the props' (-1 drawing the map's).
struct pshadow_view { float light[4], face[4]; int skip[8], world, pad[3]; };

struct pshadow_params {
    float full[2], half[2];
    float p00, p11;
    float strength, nlights, nshadow, res;
    float debug, soft, pad[4];       // debug (BL_PROP_SHADOWS_DEBUG): the first light's views; soft: the
                                     // lights' radius (BL_PROP_SHADOWS_SOFT); pad: inv on 16 bytes
    float inv[3][4];                 // view to world rows
    float light[PSHADOW_LIGHTS][4];  // each shadow light's position, its views' first slice (-1: none)
    float index[PSHADOW_LIGHTS];     // and its place in char_lights
};

static NSString *const pshadow_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct SV { float4 pos [[position]]; float3 rel; };\n"
     "struct VP { float4 light, face; int4 skip0, skip1; int world, pad0, pad1, pad2; };\n"
     // One of the six views: the axis it looks along (0 x, 1 y, 2 z) and which way; on
     // screen the next axis across, the one after up.
     "static float3 face_of(float3 r, int ax) { return ax == 0 ? r.yzx : ax == 1 ? r.zxy : r; }\n"
     "vertex SV pshadow_vs(uint id [[vertex_id]], const device float *p [[buffer(0)]], constant VP &a [[buffer(1)]],\n"
     "                     const device int *owner [[buffer(2)]]) {\n"
     "    float3 r = float3(p[id * 3], p[id * 3 + 1], p[id * 3 + 2]) - a.light.xyz;\n"
     "    if (a.world >= 0) {\n"
     "        int o = owner[int(id / 3) - a.world];\n"
     "        if (any(int4(o) == a.skip0) || any(int4(o) == a.skip1)) { SV x; x.pos = float4(0.0, 0.0, -1.0, 1.0); x.rel = 0.0; return x; }\n"
     "    }\n"
     "    float3 q = face_of(r, int(a.face.x));\n"
     "    float m = q.z * a.face.y;\n"
     "    SV o; o.pos = float4(q.x, q.y, 0.5 * m, m); o.rel = r; return o; }\n"
     "fragment float2 pshadow_fs(SV in [[stage_in]], constant VP &a [[buffer(1)]]) {\n"
     "    float d = length(in.rel);\n"
     "    if (d < a.light.w) discard_fragment();\n"
     "    return float2(d); }\n"
     "struct PP { float2 full, hsize; float p00, p11, strength, nlights, nshadow, res, debug, soft, pad1, pad2; float4 inv[3]; float4 light[4];\n"
     "            float4 index; };\n"
     "struct FL { float4 pos, color, dir, att; };\n"  // struct fog_light
     "static float3 vpos(constant PP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    if (w <= 0.0) w = 1e6;\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     // How much of light k's views round the point Pw (world) see the map's surfaces past it
     // but a prop in front: the share of it in a prop's shadow. N: the surface's facing, to
     // lift the point off it by a texel and a half. First the props in front, 5 x 5 texels 4
     // apart: their mean distance gives the blur, as a light a.soft units in radius makes it
     // (1 to 8 texels); then 5 x 5 texels across that.
     "static float blocked(constant PP &a, texture2d_array<float> views, int k, float3 Pw, float3 N) {\n"
     "    float3 r = Pw - a.light[k].xyz;\n"
     "    float texel = 2.0 * length(r) / a.res;\n"
     "    r += N * (1.5 * texel);\n"
     "    float d = length(r);\n"
     "    float3 ar = abs(r);\n"
     "    int ax = ar.x >= ar.y && ar.x >= ar.z ? 0 : ar.y >= ar.z ? 1 : 2;\n"
     "    float3 q = face_of(r, ax);\n"
     "    float s = q.z >= 0.0 ? 1.0 : -1.0;\n"
     "    float2 ndc = q.xy / (q.z * s);\n"
     "    int2 c = int2(float2(ndc.x * 0.5 + 0.5, 0.5 - 0.5 * ndc.y) * a.res);\n"
     "    uint slice = uint(a.light[k].w) + uint(ax * 2) + (s < 0.0 ? 1u : 0u);\n"
     "    float bias = 1.0 + 2.0 * texel, near = 0.0, n = 0.0, sum = 0.0;\n"
     "    for (int j = -2; j <= 2; j++)\n"
     "        for (int i = -2; i <= 2; i++) {\n"
     "            float2 m = views.read(uint2(clamp(c + int2(i, j) * 4, int2(0), int2(a.res) - 1)), slice).xy;\n"
     "            if (d <= m.x + bias && d > m.y + bias) near += m.y, n += 1.0;\n"
     "        }\n"
     "    if (n == 0.0) return 0.0;\n"
     "    near /= n;\n"
     "    float step = 0.5 * clamp(a.soft * (d - near) / max(near, 1.0) / texel, 1.0, 8.0);\n"
     "    for (int j = -2; j <= 2; j++)\n"
     "        for (int i = -2; i <= 2; i++) {\n"
     "            int2 o = int2(round(float2(i, j) * step));\n"
     "            float2 m = views.read(uint2(clamp(c + o, int2(0), int2(a.res) - 1)), slice).xy;\n"
     "            sum += d <= m.x + bias && d > m.y + bias ? 1.0 : 0.0;\n"
     "        }\n"
     "    return sum / 25.0; }\n"
     "kernel void pshadow_main(texture2d<float> zt [[texture(0)]], texture2d_array<float> views [[texture(1)]],\n"
     "                         texture2d<float, access::write> out [[texture(2)]], constant PP &a [[buffer(0)]],\n"
     "                         constant FL *L [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(gid >= uint2(a.hsize))) return;\n"
     "    int2 p = int2(gid);\n"
     "    if (zt.read(gid).x <= 0.0) { out.write(float4(1.0), gid); return; }\n"
     "    float3 P = vpos(a, zt, p);\n"
     "    float3 l = vpos(a, zt, p - int2(1, 0)), r = vpos(a, zt, p + int2(1, 0));\n"
     "    float3 u = vpos(a, zt, p - int2(0, 1)), b = vpos(a, zt, p + int2(0, 1));\n"
     "    float3 dx = abs(r.z - P.z) < abs(P.z - l.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < abs(P.z - u.z) ? b - P : P - u;\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    if (dot(N, P) > 0.0) N = -N;\n"
     "    float3 Pw = float3(dot(a.inv[0].xyz, P), dot(a.inv[1].xyz, P), dot(a.inv[2].xyz, P)) +\n"
     "                float3(a.inv[0].w, a.inv[1].w, a.inv[2].w);\n"
     "    float3 Nw = float3(dot(a.inv[0].xyz, N), dot(a.inv[1].xyz, N), dot(a.inv[2].xyz, N));\n"
     // Debugging (BL_PROP_SHADOWS_DEBUG = 10 x light + what): what 1 the distance to the map's
     // surfaces over the pixel's (0.5 equal), 2 to the props too, 3 whether in the light's cone
     // and facing it.
     "    if (a.debug > 0.0) {\n"
     "        int k = int(a.debug) / 10, what = int(a.debug) % 10;\n"
     "        if (k >= int(a.nshadow) || a.light[k].w < 0.0) { out.write(float4(0.25), gid); return; }\n"
     "        float3 r = Pw - a.light[k].xyz; float d = length(r); float3 ar = abs(r);\n"
     "        if (what == 3) { int i = int(a.index[k]); float3 ld = normalize(L[i].pos.xyz - P); float cs = dot(-ld, L[i].dir.xyz);\n"
     "            bool in = dot(L[i].dir.xyz, L[i].dir.xyz) < 0.25 || cs > L[i].dir.w;\n"
     "            out.write(float4(in ? saturate(dot(N, ld)) : 0.0), gid); return; }\n"
     "        int ax = ar.x >= ar.y && ar.x >= ar.z ? 0 : ar.y >= ar.z ? 1 : 2;\n"
     "        float3 q = face_of(r, ax); float s = q.z >= 0.0 ? 1.0 : -1.0; float2 ndc = q.xy / (q.z * s);\n"
     "        int2 c = int2(float2(ndc.x * 0.5 + 0.5, 0.5 - 0.5 * ndc.y) * a.res);\n"
     "        float2 m = views.read(uint2(clamp(c, int2(0), int2(a.res) - 1)), uint(a.light[k].w) + uint(ax * 2) + (s < 0.0 ? 1u : 0u)).xy;\n"
     "        out.write(float4(saturate((what == 2 ? m.y : m.x) / d * 0.5)), gid); return; }\n"
     "    const float3 lw = float3(0.2126, 0.7152, 0.0722);\n"
     "    float total = 0.0, occ = 0.0;\n"
     "    for (int k = 0; k < int(a.nlights); k++) {\n"
     "        float3 v = L[k].pos.xyz - P;\n"
     "        float d2 = max(dot(v, v), 64.0), d = sqrt(d2);\n"
     "        float3 ld = v / d;\n"
     "        float e = 1.0 / (L[k].att.x + L[k].att.y * d + L[k].att.z * d2);\n"
     "        if (L[k].pos.w > 0.0) { float x = d / L[k].pos.w; e *= saturate(1.0 - x * x * x * x); }\n"
     "        if (dot(L[k].dir.xyz, L[k].dir.xyz) > 0.25) {\n"
     "            float cs = dot(-ld, L[k].dir.xyz), inner = L[k].color.w, outer = L[k].dir.w;\n"
     "            if (cs <= outer) continue;\n"
     "            if (cs < inner) e *= (cs - outer) / max(inner - outer, 1e-4);\n"
     "        }\n"
     "        float li = dot(L[k].color.rgb, lw) * e * saturate(dot(N, ld));\n"
     "        if (li <= 0.0) continue;\n"
     "        total += li;\n"
     "        for (int j = 0; j < int(a.nshadow); j++)\n"
     "            if (int(a.index[j]) == k && a.light[j].w >= 0.0) occ += li * blocked(a, views, j, Pw, Nw);\n"
     "    }\n"
     "    out.write(float4(total > 0.0 ? 1.0 - a.strength * occ / total : 1.0), gid); }\n";

static id<MTLLibrary> pshadow_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:pshadow_source options:nil error:&error];
        if (!lib) bl_fatal("object shadow shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// The views' pipelines: the map's surfaces into both distances (props 0), the props into
// the second; each keeps the nearest (blend min).
static id<MTLRenderPipelineState> pshadow_pipeline(int props)
{
    static id<MTLRenderPipelineState> p[2];
    if (p[props]) return p[props];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [pshadow_library() newFunctionWithName:@"pshadow_vs"];
    d.fragmentFunction = [pshadow_library() newFunctionWithName:@"pshadow_fs"];
    MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
    c.pixelFormat = MTLPixelFormatRG16Float;
    c.blendingEnabled = YES;
    c.rgbBlendOperation = c.alphaBlendOperation = MTLBlendOperationMin;
    c.sourceRGBBlendFactor = c.destinationRGBBlendFactor = MTLBlendFactorOne;
    c.sourceAlphaBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOne;
    c.writeMask = props ? MTLColorWriteMaskGreen : MTLColorWriteMaskRed | MTLColorWriteMaskGreen;
    NSError *error = nil;
    p[props] = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p[props]) bl_fatal("object shadow pipeline: %s", error.localizedDescription.UTF8String);
    return p[props];
}

// Light `slot`'s six views, round pos. Props whose bounds hold the light (within 4 units)
// are its fittings (a spot under the bar's counter, a lamp's shade) and cast none of its
// shadows, as the map compiler had it.
static void pshadow_draw_views(int slot, const float pos[3])
{
    int res = env_pshadow_res, skip[8] = {-1, -1, -1, -1, -1, -1, -1, -1}, nskip = 0;
    for (int b = 0; b < pshadow_nbox && nskip < 8; b++) {
        const float *x = pshadow_box[b];
        if (pos[0] > x[0] - 4 && pos[0] < x[3] + 4 && pos[1] > x[1] - 4 && pos[1] < x[4] + 4 && pos[2] > x[2] - 4 && pos[2] < x[5] + 4)
            skip[nskip++] = b;
    }
    if (!pshadow_views || (int)pshadow_views.width != res) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                      width:(NSUInteger)res
                                                                                     height:(NSUInteger)res
                                                                                  mipmapped:NO];
        td.textureType = MTLTextureType2DArray;
        td.arrayLength = 6 * PSHADOW_LIGHTS;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        pshadow_views = [mtl newTextureWithDescriptor:td];
        memset(pshadow_slot, 0, sizeof pshadow_slot);
    }
    for (int f = 0; f < 6; f++) {
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        rp.colorAttachments[0].texture = pshadow_views;
        rp.colorAttachments[0].slice = (NSUInteger)(slot * 6 + f);
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(60000, 60000, 0, 0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        BLRender *e = stat_render(rp, "pshadow_views");
        struct pshadow_view v = {{pos[0], pos[1], pos[2], 0.5f}, {(float)(f / 2), f & 1 ? -1.0f : 1.0f, 0, 0}, {0}, -1, {0}};
        memcpy(v.skip, skip, sizeof skip);
        [e setViewport:(MTLViewport){0, 0, res, res, 0, 1}];
        [e setScissorRect:(MTLScissorRect){0, 0, (NSUInteger)res, (NSUInteger)res}];
        [e setCullMode:MTLCullModeNone];
        [e setVertexBuffer:pshadow_mesh offset:0 atIndex:0];
        [e setVertexBuffer:pshadow_owner offset:0 atIndex:2];
        [e setRenderPipelineState:pshadow_pipeline(0)];
        [e setVertexBytes:&v length:sizeof v atIndex:1];
        [e setFragmentBytes:&v length:sizeof v atIndex:1];
        if (pshadow_world) [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)(3 * pshadow_world)];
        v.light[3] = env_pshadow_near, v.world = (int)pshadow_world;
        [e setRenderPipelineState:pshadow_pipeline(1)];
        [e setVertexBytes:&v length:sizeof v atIndex:1];
        [e setFragmentBytes:&v length:sizeof v atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:(NSUInteger)(3 * pshadow_world)
              vertexCount:(NSUInteger)(3 * pshadow_props)];
        [e endEncoding];
    }
    memcpy(pshadow_slot[slot].pos, pos, 12);
    pshadow_slot[slot].valid = 1;
    if (getenv("BL_PROP_SHADOWS_LOG"))
        fprintf(stderr, "[metal] object shadows: views of the light at %.0f %.0f %.0f, %d of its fittings left out\n", pos[0], pos[1],
                pos[2], nskip);
}

static struct pshadow_params pshadow_frame;
static struct ao_params pshadow_result_params;

// Before the traces: the shadow lights' views (drawing at most one light's new ones) and
// the trace's parameters; 0 when no light is near.
static int pshadow_prepare(const struct ao_params *ap)
{
    int n = view_lights();
    if (!n) return 0;
    struct pshadow_params *a = &pshadow_frame;
    memset(a, 0, sizeof *a);
    a->full[0] = ap->full[0], a->full[1] = ap->full[1], a->half[0] = ap->half[0], a->half[1] = ap->half[1];
    a->p00 = ap->p00, a->p11 = ap->p11, a->strength = env_pshadow_strength, a->nlights = (float)frame_nchar;
    a->res = (float)env_pshadow_res;
    a->debug = getenv("BL_PROP_SHADOWS_DEBUG") ? (float)atof(getenv("BL_PROP_SHADOWS_DEBUG")) : 0;
    a->soft = env_pshadow_soft;
    // The shadow lights: the brightest at the camera, as much as it sees them (a lamp upstairs
    // lights nothing the camera sees).
    int pick[PSHADOW_LIGHTS], ns = 0;
    float best[PSHADOW_LIGHTS];
    for (int i = 0; i < frame_nchar; i++) {
        const float *c = char_lights[i].color, *t = char_lights[i].att;
        float v[3] = {frame_wpos[i][0] - frame_cam[0], frame_wpos[i][1] - frame_cam[1], frame_wpos[i][2] - frame_cam[2]};
        float d2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2], d = sqrtf(d2);
        float score = (0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]) / (t[0] + t[1] * d + t[2] * d2 + 1) * frame_wvis[i];
        if (frame_wvis[i] < 0.5f) continue;
        int j = ns < PSHADOW_LIGHTS ? ns++ : PSHADOW_LIGHTS;
        if (j == PSHADOW_LIGHTS && score <= best[PSHADOW_LIGHTS - 1]) continue;
        if (j == PSHADOW_LIGHTS) j = PSHADOW_LIGHTS - 1;
        while (j > 0 && best[j - 1] < score) pick[j] = pick[j - 1], best[j] = best[j - 1], j--;
        pick[j] = i, best[j] = score;
    }
    a->nshadow = (float)ns;
    // view_rows: world to view, a rotation and a shift; back is the transpose.
    for (int c = 0; c < 3; c++) {
        for (int r = 0; r < 3; r++) a->inv[c][r] = view_rows[r][c];
        a->inv[c][3] = -(view_rows[0][c] * view_rows[0][3] + view_rows[1][c] * view_rows[1][3] + view_rows[2][c] * view_rows[2][3]);
    }
    int taken[PSHADOW_LIGHTS] = {0}, slot_of[PSHADOW_LIGHTS];
    for (int i = 0; i < ns; i++) {
        slot_of[i] = -1;
        for (int s = 0; s < PSHADOW_LIGHTS; s++)
            if (pshadow_slot[s].valid && !taken[s] && !memcmp(pshadow_slot[s].pos, frame_wpos[pick[i]], 12)) {
                slot_of[i] = s, taken[s] = 1;
                break;
            }
    }
    int drawn = 0;
    for (int i = 0; i < ns; i++) {
        if (slot_of[i] < 0 && !drawn) {
            int s = 0;
            while (s < PSHADOW_LIGHTS && taken[s]) s++;
            pshadow_draw_views(s, frame_wpos[pick[i]]);
            slot_of[i] = s, taken[s] = 1, drawn = 1;
        }
        for (int k = 0; k < 3; k++) a->light[i][k] = frame_wpos[pick[i]][k];
        a->light[i][3] = slot_of[i] < 0 ? -1 : (float)(slot_of[i] * 6);
        a->index[i] = (float)pick[i];
    }
    LOG_ONCE("[metal] object shadows: %d lights, %ld + %ld triangles, views %d across\n", ns, pshadow_world, pshadow_props,
             env_pshadow_res);
    fog_views = pshadow_views, fog_nviews = ns, fog_view_res = env_pshadow_res;
    for (int i = 0; i < ns; i++) fog_view_light[i] = a->index[i], fog_view_slice[i] = a->light[i][3];
    memcpy(fog_view_rot, a->inv, sizeof fog_view_rot);
    if (getenv("BL_PROP_SHADOWS_LOG") && frames % 60 == 0)
        for (int j = 0, i; j < ns && (i = pick[j]) >= 0; j++)
            fprintf(stderr, "[metal] object shadows: frame %lu light %d at %.0f %.0f %.0f colour %.0f %.0f %.0f spot %d, camera %.0f %.0f %.0f\n",
                    frames, i, frame_wpos[i][0], frame_wpos[i][1], frame_wpos[i][2], char_lights[i].color[0], char_lights[i].color[1],
                    char_lights[i].color[2], (char_lights[i].dir[0] * char_lights[i].dir[0] + char_lights[i].dir[1] * char_lights[i].dir[1] + char_lights[i].dir[2] * char_lights[i].dir[2]) > 0.25f, frame_cam[0], frame_cam[1], frame_cam[2]);
    return 1;
}

// The trace into ao_texture 25, in post_traces' encoder.
static void pshadow_trace(BLCompute *c, id<MTLTexture> z)
{
    static id<MTLComputePipelineState> k;
    [c setComputePipelineState:kernel_of(pshadow_library(), @"pshadow_main", &k)];
    [c setTexture:z atIndex:0];
    [c setTexture:pshadow_views atIndex:1];
    [c setTexture:ao_texture(25, MTLPixelFormatR16Float, z.width, z.height) atIndex:2];
    [c setBytes:&pshadow_frame length:sizeof pshadow_frame atIndex:0];
    [c setBytes:char_lights length:sizeof char_lights[0] * (size_t)frame_nchar atIndex:1];
    [c dispatchAlongside:MTLSizeMake((z.width + 7) / 8, (z.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

// After the trace: the occlusion's filter and upsample; multiplied in as it is, but not on
// bright pixels.
static void pshadow_run(id<MTLTexture> z, id<MTLTexture> depth, const struct ao_params *ap)
{
    id<MTLTexture> raw = ao_texture(25, MTLPixelFormatR16Float, z.width, z.height);
    id<MTLTexture> soft = ao_texture(26, MTLPixelFormatRG32Float, z.width, z.height);
    ao_pass(2, soft, raw, z, ap);
    id<MTLTexture> full = ao_texture(27, MTLPixelFormatR8Unorm, depth.width, depth.height);
    ao_pass(7, full, soft, depth, ap);
    pshadow_result = full, pshadow_result_params = *ap;
    pshadow_result_params.strength = 1, pshadow_result_params.glow = 1, pshadow_result_params.power = 1;
}

// Called by pass() for a new pass on the back buffer, after contact_apply.
static void pshadow_apply(BLRender *e, id<MTLTexture> color, int has_depth)
{
    MTLPixelFormat df = has_depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
    [e setRenderPipelineState:ao_pipeline(env_pshadow_show ? 4 : 3, color.pixelFormat, df)];
    static id<MTLDepthStencilState> none;
    if (!none) none = [mtl newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    [e setDepthStencilState:none];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, color.width, color.height, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, color.width, color.height}];
    [e setFragmentTexture:pshadow_result atIndex:0];
    [e setFragmentBytes:&pshadow_result_params length:sizeof pshadow_result_params atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    pshadow_result = nil;
}

// --- rain effects ---------------------------------------------------------------------------
//
// BL_WET (the Enhanced tab's "Rain Effects", default on): where it rains, the hard surfaces
// the sky reaches are wet (material_wet: grass, dirt, sand and the like stay dry; puddles
// only on streets, pavements and other hard ground; the class rides on the surface
// facing's roughness, 3 apart): darker, glossy, and reflecting the street's lamps
// and neon through the screen-space reflections, with puddles on flat ground and, while
// rain is falling, rings spreading on them. A map rains when its entities hold one of the
// game's rain emitters (wet_note_map: Santa Monica's streets, the pier, the beach house,
// the ocean house); rain is falling while the particle sheet holding its drop is drawn
// from (wet_rain_sheet: particles/dropletfast.tga, known by its pixels' fingerprint as
// tex_hires.m takes them). The ground is wet only once rain has fallen on it (wet_soak:
// some of those maps rain only part of the time). What is under a roof stays dry: a
// height map round the camera, WET_SPAN units across and seen from above (wet_height:
// the object shadows' casters, the map's surfaces and its props), holds the highest thing
// over each point, and a point more than a few units below it is covered; its edges are
// soft. At half resolution after the occlusion's view depth, wet_run writes each pixel's
// reflection normal and roughness (a puddle flat and smooth, rings and all; wet ground
// its own bumps, smoother) and how wet it is and how much puddle; ssr_trace traces those
// pixels too (with Reflections off, only those), and post_apply darkens them and adds what
// they reflect, more at a grazing angle. Characters stay dry. A map that does not rain
// stays dry. Wet ground is smoother than the dry (its roughness at 0.3, other surfaces 0.5).

#define WET_SPAN 4096.0f
#define WET_RES 2048

static atomic_int wet_map;   // 1: the open map rains
static atomic_int wet_fresh;  // 1: the map was just opened (wet_run's soak starts again)
static float wet_rain;        // how hard it is falling now (0..1), eased
static float wet_soak;        // how wet the ground is (0..1): soaks while it rains, dries after

static void wet_note_map(const char *host_path)
{
    int rain = 0;
    FILE *f = fopen(host_path, "rb");
    if (f) {
        int32_t head[6];  // ident, version, then the entities lump: offset, length, version, fourCC
        if (fread(head, sizeof head, 1, f) == 1 && head[3] > 0 && head[3] < (64 << 20) && !fseek(f, head[2], SEEK_SET)) {
            char *e = malloc((size_t)head[3] + 1);
            if (e && fread(e, 1, (size_t)head[3], f) == (size_t)head[3]) {
                for (int32_t i = 0; i < head[3]; i++) e[i] = !e[i] ? ' ' : e[i] >= 'A' && e[i] <= 'Z' ? (char)(e[i] + 32) : e[i];
                e[head[3]] = 0;
                rain = strstr(e, "rain_follow_emitter") || strstr(e, "rain_box");
            }
            free(e);
        }
        fclose(f);
    }
    atomic_store(&wet_map, rain);
    atomic_store(&wet_fresh, 1);
    fprintf(stderr, "[metal] rain effects: %s\n", rain ? "the map rains" : "no rain on this map");
}

// Only the maps that rain (and then only once rain has fallen: wet_soak).
static int wet_on(void) { return env_wet && atomic_load(&wet_map); }

// The game packs the sprites its particle systems use into shared 256x256 sheets, each
// at a step of 8 texels from the top left (the main menu's smoke rewrites its sheets as it
// goes). A sheet is the rain's when it holds the drop (particles/dropletfast.tga, 5x25),
// either way up; its splash ring (fortituderings.tga, 64x64) is looked for on the same
// sheet. Their places pick out the rain's draws among the sheet's others (rain_kind).
static void wet_rain_sheet(struct obj *tex)
{
    // The last version's copy (rain_sheet_hires); texture_of already let it go unless upscales are off.
    if (env_upscale_off && tex->rain && tex->hires) CFRelease(tex->hires), tex->hires = NULL;
    tex->rain = 0, tex->rain_flip = 0;
    memset(tex->rain_drop, 0, sizeof tex->rain_drop), memset(tex->rain_ring, 0, sizeof tex->rain_ring);
    if (tex->format != 21 || tex->width != 256 || tex->height != 256) return;  // A8R8G8B8
    const uint8_t *px = bl_g2h(tex->subs[0]->mem);
    uint32_t pitch = tex->subs[0]->pitch;
    static const uint64_t drop[2] = {0x692c768f1a954a2dull, 0x2293f0ced9b0b8a8ull};
    static const uint64_t ring[2] = {0xe80f374e835e9b5eull, 0x011eefa3a97a53f7ull};
    static const uint8_t drop_alpha[2] = {18, 108};  // the drop's top row's third texel, either way up
    for (uint32_t y = 0; y + 25 <= tex->height && !tex->rain; y += 8)
        for (uint32_t x = 0; x + 5 <= tex->width && !tex->rain; x += 8)
            for (int f = 0; f < 2; f++)
                if (px[y * pitch + (x + 2) * 4 + 3] == drop_alpha[f] &&
                    bl_tex_key(5, 25, tex->format, px + y * pitch + x * 4, pitch) == drop[f]) {
                    tex->rain = 1, tex->rain_flip = (uint8_t)f;
                    tex->rain_drop[0] = (uint16_t)x, tex->rain_drop[1] = (uint16_t)y;
                    tex->rain_drop[2] = 5, tex->rain_drop[3] = 25;
                    break;
                }
    if (!tex->rain) return;
    for (uint32_t y = 0; y + 64 <= tex->height && !tex->rain_ring[2]; y += 8)
        for (uint32_t x = 0; x + 64 <= tex->width && !tex->rain_ring[2]; x += 8) {
            uint64_t k = bl_tex_key(64, 64, tex->format, px + y * pitch + x * 4, pitch);
            if (k == ring[0] || k == ring[1])
                tex->rain_ring[0] = (uint16_t)x, tex->rain_ring[1] = (uint16_t)y, tex->rain_ring[2] = tex->rain_ring[3] = 64;
        }
    if (tex->hires) CFRelease(tex->hires);
    id<MTLTexture> h = rain_sheet_hires(tex);
    tex->hires = h ? (__bridge_retained void *)h : NULL;
    fprintf(stderr, "[metal] rain: the particle sheet with its drop at %u,%u%s, splash ring %s%u,%u\n", tex->rain_drop[0],
            tex->rain_drop[1], tex->rain_flip ? " (upside down)" : "", tex->rain_ring[2] ? "at " : "not found ",
            tex->rain_ring[0], tex->rain_ring[1]);
}

struct wet_params {
    float inv[3][4];  // view to world
    float half[2], full[2];
    float p00, p11;
    float wet, rain;  // how wet the ground is (wet_soak); how hard it is falling
    float centre[2];  // the height map's middle (world x, y)
    float span, time; // its half width; seconds, for the rings
    float covered;   // 1 when the height map is drawn
    float nlights;   // frame_lights, for the glints
    float sheen;     // the dry hard ground's lamp glints, how strong (DRY_SHEEN; 0 none)
    float pad;
};

static NSString *const wet_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct WP { float4 inv[3]; float2 hsize, full; float p00, p11, wet, rain; float2 centre; float span, time;\n"
     "            float covered, nlights, sheen, pad3; };\n"
     "struct FL { float4 pos, color, dir, att; };\n"  // struct fog_light
     "struct HP { float2 centre; float span, pad; };\n"
     "struct HV { float4 pos [[position]]; };\n"
     // The height map: the casters seen from above, the highest nearest (depth (16384 - z) / 32768).
     "vertex HV wet_height_vs(uint id [[vertex_id]], const device float *p [[buffer(0)]], constant HP &a [[buffer(1)]]) {\n"
     "    float3 q = float3(p[id * 3], p[id * 3 + 1], p[id * 3 + 2]);\n"
     "    HV o; o.pos = float4((q.xy - a.centre) / a.span, saturate((16384.0 - q.z) / 32768.0), 1.0); return o; }\n"
     "static float3 vpos(constant WP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    if (w <= 0.0) w = 1e6;\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     // Dave Hoskins' hash, value noise and four octaves of it.
     "static float hash(float2 p) {\n"
     "    float3 q = fract(float3(p.xyx) * 0.1031); q += dot(q, q.yzx + 33.33); return fract((q.x + q.y) * q.z); }\n"
     "static float noise(float2 p) {\n"
     "    float2 i = floor(p), f = fract(p), u = f * f * (3.0 - 2.0 * f);\n"
     "    return mix(mix(hash(i), hash(i + float2(1.0, 0.0)), u.x), mix(hash(i + float2(0.0, 1.0)), hash(i + 1.0), u.x), u.y); }\n"
     "static float fbm(float2 p) {\n"
     "    float s = 0.0, k = 0.5;\n"
     "    for (int i = 0; i < 4; i++) s += k * noise(p), p = p * 2.03 + 17.1, k *= 0.5;\n"
     "    return s; }\n"
     // How open to the sky a world point is (0 covered, 1 open): five reads two texels apart.
     "static float open_sky(constant WP &a, depth2d<float> hm, float3 x) {\n"
     "    if (a.covered < 0.5) return 1.0;\n"
     "    float2 uv = float2(0.5 + 0.5 * (x.x - a.centre.x) / a.span, 0.5 - 0.5 * (x.y - a.centre.y) / a.span);\n"
     "    if (any(uv <= 0.0) || any(uv >= 1.0)) return 1.0;\n"
     "    int2 res = int2(hm.get_width(), hm.get_height()), c = int2(uv * float2(res));\n"
     "    const int2 o[5] = { int2(0, 0), int2(2, 0), int2(-2, 0), int2(0, 2), int2(0, -2) };\n"
     "    float s = 0.0;\n"
     "    for (int i = 0; i < 5; i++) {\n"
     "        float d = hm.read(uint2(clamp(c + o[i], int2(0), res - 1)));\n"
     "        s += x.z > 16384.0 - d * 32768.0 - 8.0 ? 1.0 : 0.0;\n"
     "    }\n"
     "    return s / 5.0; }\n"
     // Rings from drops landing at random in cells `size` units across, each about once a
     // second: the slope of the spreading wave, fading as it grows.
     "static float2 rings(float2 x, float t, float size, float seed) {\n"
     "    float2 c = floor(x / size), g = 0.0;\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            float2 cell = c + float2(i, j);\n"
     "            float h = hash(cell + seed), h2 = hash(cell + seed + 19.19);\n"
     "            float2 d = x - (cell + 0.15 + 0.7 * float2(h, h2)) * size;\n"
     "            float ph = fract(t * 0.85 + h * 13.7), r = length(d);\n"
     "            float k = (r - ph * size * 0.7) / (0.1 * size);\n"
     "            float s = cos(k * 3.14159) * exp(-k * k) * (1.0 - ph) * (1.0 - ph);\n"
     "            if (r > 1e-3) g += d / r * s;\n"
     "        }\n"
     "    return g; }\n"
     // The surface facing's packing (d3d9_shader.c ps_surface; ssr_source surf_class).
     "static float surf_class(float w) { return floor((w + 1.5) / 3.0); }\n"
     "static float surf_rough(float w) {\n"
     "    float r = w - 3.0 * surf_class(w); return r < -0.5 ? -1.0 : floor(r * 16.0 + 1e-3) / 15.0; }\n"
     "static float surf_dip(float w) {\n"
     "    float r = w - 3.0 * surf_class(w), t = floor((r < -0.5 ? r + 1.0 : r) * 256.0 + 0.5);\n"
     "    return (t - 16.0 * floor(t / 16.0 + 1e-3)) / 15.0; }\n"
     // n: the reflection's normal (view space) and roughness; m: how wet, how much puddle;
     // g: the lamps' glints on the wet ground, and faintly on dry hard ground (a.sheen).
     "kernel void wet_main(texture2d<float> zt [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                     texture2d<float> surf [[texture(2)]], depth2d<float> hm [[texture(3)]],\n"
     "                     texture2d<float, access::write> outn [[texture(4)]],\n"
     "                     texture2d<float, access::write> outm [[texture(5)]],\n"
     "                     texture2d<float, access::write> outg [[texture(6)]],\n"
     "                     constant WP &a [[buffer(0)]], constant FL *fl [[buffer(1)]],\n"
     "                     uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(gid >= uint2(a.hsize))) return;\n"
     "    int2 p = int2(gid);\n"
     "    float w = zt.read(gid).x;\n"
     "    if (w <= 0.0 || info.read(uint2(min(p * 2, int2(a.full) - 1))).w < -0.5) {\n"
     "        outn.write(float4(0.0, 0.0, -1.0, 1.0), gid), outm.write(float4(0.0), gid), outg.write(float4(0.0), gid);\n"
     "        return; }\n"
     "    float3 P = vpos(a, zt, p);\n"
     "    float3 l = vpos(a, zt, p - int2(1, 0)), r = vpos(a, zt, p + int2(1, 0));\n"
     "    float3 u = vpos(a, zt, p - int2(0, 1)), b = vpos(a, zt, p + int2(0, 1));\n"
     "    float3 dx = abs(r.z - P.z) < abs(P.z - l.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < abs(P.z - u.z) ? b - P : P - u;\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    if (dot(N, P) > 0.0) N = -N;\n"
     "    float3 Pw = float3(dot(a.inv[0].xyz, P), dot(a.inv[1].xyz, P), dot(a.inv[2].xyz, P)) +\n"
     "                float3(a.inv[0].w, a.inv[1].w, a.inv[2].w);\n"
     "    float3 Nw = float3(dot(a.inv[0].xyz, N), dot(a.inv[1].xyz, N), dot(a.inv[2].xyz, N));\n"
     "    float open = open_sky(a, hm, Pw + Nw * 6.0);\n"
     // Walls half as wet as the ground, the undersides of things not at all.
     "    float4 sf = surf.read(uint2(float2(gid) * float2(surf.get_width(), surf.get_height()) / a.hsize));\n"
     // Only the materials that take the rain (material_wet): hard ground puddles too.
     "    float kind = surf_class(sf.w), rough = surf_rough(sf.w), dip = surf_dip(sf.w);\n"
     "    float wet = a.wet * open * saturate(0.55 + 0.6 * Nw.z) * step(0.5, kind);\n"
     // Wet and drier patches.
     "    wet *= mix(0.6, 1.0, smoothstep(0.35, 0.65, fbm(Pw.xy / 180.0 + 7.3)));\n"
     // Puddles on flat ground: the low patches of a slow noise, ragged at the edges, and
     // the texture's own cracks and potholes where a second noise lets them hold water.
     "    float n = fbm(Pw.xy / 300.0) + 0.12 * fbm(Pw.xy / 40.0);\n"
     "    float flat = smoothstep(0.94, 0.985, Nw.z) * open * smoothstep(0.5, 1.0, a.wet) * step(1.5, kind);\n"
     "    float puddle = max(smoothstep(0.6, 0.66, n), smoothstep(0.45, 0.8, dip) * smoothstep(0.5, 0.62, n)) * flat;\n"
     "    wet = max(wet, puddle);\n"
     "    bool known = dot(sf.xyz, sf.xyz) > 0.5;\n"
     "    float3 Nd = known ? sf.xyz : N;\n"
     "    rough = known && rough >= 0.0 ? rough : 0.5;\n"
     "    float2 g = a.rain * (rings(Pw.xy, a.time, 14.0, 0.0) + 0.7 * rings(Pw.xy + 5.3, a.time * 1.13 + 0.37, 9.0, 41.0));\n"
     "    float3 up = normalize(float3(-g * 0.35, 1.0));\n"
     "    float3 Np = normalize(a.inv[0].xyz * up.x + a.inv[1].xyz * up.y + a.inv[2].xyz * up.z);\n"
     "    float3 Nr = normalize(mix(Nd, Np, puddle));\n"
     "    float rr = mix(rough * (kind > 1.5 ? 0.3 : 0.5), 0.03, puddle);\n"
     "    outn.write(float4(Nr, rr), gid);\n"
     "    outm.write(float4(wet, puddle, 0.0, 0.0), gid);\n"
     // The glints: each of the map's lamps seen in the wet ground, so a lamp out of the
     // picture still shines in it. The bulb itself is what shows, so neither a spot's cone
     // nor the radius its light ends at (a street lamp's is under 400 units, pointing down)
     // limits it, only the fall-off with distance. GGX on the wet facing, smoothed by how
     // wet it is, with water's Fresnel; the map compiler's intensities are the game's own
     // light (the lit colour over the texture's) to within a factor of 2 or so.
     // Dry hard ground (streets, pavements: material_wet's 2) shows them too, broad and
     // faint, as stone and asphalt do under a lamp: its own roughness, a dry surface's
     // Fresnel, times a.sheen.
     "    float3 G = 0.0;\n"
     "    float sheen = wet > 0.01 ? 0.0 : a.sheen * step(1.5, kind);\n"
     "    if (wet > 0.01 || sheen > 0.0) {\n"
     "        float rg = wet > 0.01 ? max(mix(rough, rr, saturate(wet)), 0.1) : max(rough, 0.35), al = rg * rg * rg * rg;\n"
     "        float3 V = -normalize(P); float nv = saturate(dot(Nr, V)) + 1e-4;\n"
     "        for (int i = 0; i < int(a.nlights); i++) {\n"
     "            float3 v = fl[i].pos.xyz - P;\n"
          // Not on the lamp's own head (within 24 units of its light, which sits in the
          // globe: the rim of the hood over it): a glint there, a texel thin at half
          // resolution and as bright as they go, flickered with each frame's jitter.
     "            if (dot(v, v) < 24.0 * 24.0) continue;\n"
     "            float d2 = max(dot(v, v), 64.0), dd = sqrt(d2);\n"
     "            float3 L = v / dd;\n"
     "            float nl = saturate(dot(Nr, L));\n"
     "            if (nl <= 0.0) continue;\n"
     "            float lum = dot(fl[i].color.xyz, float3(0.2126, 0.7152, 0.0722));\n"
     "            float e = lum / (fl[i].att.x + fl[i].att.y * dd + fl[i].att.z * d2);\n"
     "            float3 H = normalize(L + V);\n"
     "            float nh = saturate(dot(Nr, H)), vh = saturate(dot(V, H));\n"
     "            float dn = nh * nh * (al - 1.0) + 1.0, D = al / (3.14159 * dn * dn);\n"
     "            float vis = 0.5 / (nl * sqrt(nv * nv * (1.0 - al) + al) + nv * sqrt(nl * nl * (1.0 - al) + al));\n"
     "            float F = (wet > 0.01 ? 0.02 : 0.04) + (wet > 0.01 ? 0.98 : 0.96) * pow(1.0 - vh, 5.0);\n"
     "            G += fl[i].color.xyz / max(lum, 1e-6) * (e * D * vis * nl * F);\n"
     "        }\n"
     "    }\n"
     "    if (sheen > 0.0) G *= sheen;\n"
     "    outg.write(float4(min(G * 3.14159, float3(4.0)), 0.0), gid); }\n";

static id<MTLLibrary> wet_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:wet_source options:nil error:&error];
        if (!lib) bl_fatal("rain effects shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

static id<MTLTexture> wet_heights;
static float wet_centre[2];
static int wet_heights_note = -1;  // the map's casters it was drawn from (pshadow_held_note)

// The height map round the camera at cam (world), redrawn when the camera nears its edge
// or the map's casters change; 0 while there are none.
static int wet_height(const float cam[2])
{
    pshadow_ready();
    if (!wet_heights) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                      width:WET_RES height:WET_RES
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        wet_heights = [mtl newTextureWithDescriptor:td];
    }
    if (!pshadow_mesh || pshadow_held_note != atomic_load(&pshadow_notes)) return 0;
    if (wet_heights_note == pshadow_held_note && fabsf(cam[0] - wet_centre[0]) < WET_SPAN / 4 &&
        fabsf(cam[1] - wet_centre[1]) < WET_SPAN / 4)
        return 1;
    static id<MTLRenderPipelineState> pipe;
    static id<MTLDepthStencilState> highest;
    if (!pipe) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [wet_library() newFunctionWithName:@"wet_height_vs"];
        d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        NSError *error = nil;
        pipe = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipe) bl_fatal("rain effects pipeline: %s", error.localizedDescription.UTF8String);
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionLess;
        dd.depthWriteEnabled = YES;
        highest = [mtl newDepthStencilStateWithDescriptor:dd];
    }
    float c[2] = {floorf(cam[0] / 256) * 256, floorf(cam[1] / 256) * 256};
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.depthAttachment.texture = wet_heights;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, "wet_heights");
    struct { float centre[2], span, pad; } v = {{c[0], c[1]}, WET_SPAN / 2, 0};
    [e setViewport:(MTLViewport){0, 0, WET_RES, WET_RES, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, WET_RES, WET_RES}];
    [e setCullMode:MTLCullModeNone];
    [e setRenderPipelineState:pipe];
    [e setDepthStencilState:highest];
    [e setVertexBuffer:pshadow_mesh offset:0 atIndex:0];
    [e setVertexBytes:&v length:sizeof v atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)(3 * (pshadow_world + pshadow_props))];
    [e endEncoding];
    wet_centre[0] = c[0], wet_centre[1] = c[1], wet_heights_note = pshadow_held_note;
    return 1;
}

// The night mist (BL_MIST, the Enhanced tab's "Night Mist", default on): outdoors, a low
// mist in the haze's trace (fog_at, mist_at), thickest on the ground and thinning over
// BL_MIST_HEIGHT units (default 300) up, at BL_MIST_DENSITY a unit (default 0.0018: about
// half the view gets through 1000 units of street, a sixth through 2000), in drifting
// banks and gaps, starting 150 units out so what is near stays clear. It hides the distance in a dark amber-grey, a city's sodium lamps in smog.
// It leaves the lamps' haze as it is. What is under a roof has none: the rain's height map (wet_height) says where the sky is, so
// without one (no map surfaces yet) there is no mist.
static float env_mist_density = -1, env_mist_height;
static id<MTLTexture> mist_heights(void) { return wet_heights; }
static int mist_prepare(void)
{
    if (!env_mist) return 0;
    if (env_mist_density < 0) {
        env_mist_density = getenv("BL_MIST_DENSITY") ? (float)atof(getenv("BL_MIST_DENSITY")) : 0.0018f;
        env_mist_height = getenv("BL_MIST_HEIGHT") ? (float)atof(getenv("BL_MIST_HEIGHT")) : 300;
    }
    if (env_mist_density <= 0) return 0;
    view_lights();  // frame_cam
    float cam[2] = {frame_cam[0], frame_cam[1]};
    if (!wet_height(cam)) return 0;
    for (int c = 0; c < 3; c++) {
        for (int r = 0; r < 3; r++) mist_now.rot[c][r] = view_rows[r][c];
        mist_now.rot[c][3] = frame_cam[c];
    }
    static double start;
    double now = CFAbsoluteTimeGetCurrent();
    if (!start) start = now;
    float m[4] = {env_mist_density, env_mist_height, frame_cam[2] - 64, (float)fmod(now - start, 20000)};
    float col[4] = {0.18f, 0.145f, 0.1f, 0};
    float hm[4] = {wet_centre[0], wet_centre[1], WET_SPAN / 2, 1};
    memcpy(mist_now.mist, m, sizeof m), memcpy(mist_now.col, col, sizeof col), memcpy(mist_now.hm, hm, sizeof hm);
    return 1;
}

// From the half-resolution view depth z; 0 when it did not run this frame. rain: a map that
// rains (wet_on); with reflections on it also runs dry, for the dry ground's lamp glints
// (DRY_SHEEN), with nothing wet.
#define DRY_SHEEN 0.35f
static int wet_run(id<MTLTexture> color, id<MTLTexture> z, const struct ao_params *ap, int rain)
{
    wet_normals = wet_amounts = wet_glints = nil;
    double now = CFAbsoluteTimeGetCurrent();
    if (rain) {
        // How hard it is falling: towards 1 while the rain is drawn, to 0 two seconds after.
        static double last, seen;
        double dt = last ? fmin(now - last, 0.5) : 0;
        last = now;
        if (wet_rain_frame + 1 >= frames) seen = now;
        int falling = now - seen < 2;
        wet_rain += (falling - wet_rain) * (float)(1 - exp(-dt / 1.5));
        // The ground soaks in a few seconds of rain and takes minutes to dry. A map opened
        // with rain falling (seen in its first three seconds) starts out wet.
        static double opened;
        if (atomic_exchange(&wet_fresh, 0)) opened = now, wet_soak = 0;
        if (falling && now - opened < 3) wet_soak = 1;
        wet_soak += (falling - wet_soak) * (float)(1 - exp(-dt / (falling ? 6.0 : 120.0)));
    } else {
        wet_soak = wet_rain = 0;
    }
    float sheen = ssr_on() ? DRY_SHEEN : 0;
    if (wet_soak < 0.01f && sheen <= 0) return 0;
    struct wet_params w = {{{0}}, {ap->half[0], ap->half[1]}, {ap->full[0], ap->full[1]}, ap->p00, ap->p11,
                          wet_soak < 0.01f ? 0 : wet_soak, wet_rain};
    w.sheen = sheen;
    for (int c = 0; c < 3; c++) {
        for (int r = 0; r < 3; r++) w.inv[c][r] = view_rows[r][c];
        w.inv[c][3] = -(view_rows[0][c] * view_rows[0][3] + view_rows[1][c] * view_rows[1][3] + view_rows[2][c] * view_rows[2][3]);
    }
    float cam[2] = {w.inv[0][3], w.inv[1][3]};
    w.covered = (float)wet_height(cam);
    w.centre[0] = wet_centre[0], w.centre[1] = wet_centre[1], w.span = WET_SPAN / 2;
    w.time = (float)fmod(now, 1000.0);
    w.nlights = (float)view_lights();
    static id<MTLTexture> n, m, gl, none;
    if (!n || n.width != z.width || n.height != z.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:z.width height:z.height
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        n = [mtl newTextureWithDescriptor:td];
        gl = [mtl newTextureWithDescriptor:td];
        td.pixelFormat = MTLPixelFormatRG16Float;
        m = [mtl newTextureWithDescriptor:td];
    }
    if (!none) {  // 1x1, all 0: no surface facing known
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:SURFACE_FORMAT width:1
                                                                                     height:1 mipmapped:NO];
        none = [mtl newTextureWithDescriptor:td];
        uint16_t zero[4] = {0};
        [none replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero bytesPerRow:sizeof zero];
    }
    static id<MTLComputePipelineState> k;
    BLCompute *e = stat_compute("wet");
    [e setComputePipelineState:kernel_of(wet_library(), @"wet_main", &k)];
    [e setTexture:z atIndex:0];
    [e setTexture:info_texture(color) atIndex:1];
    [e setTexture:surface_frame == frames ? surface_texture(color) : none atIndex:2];
    [e setTexture:wet_heights atIndex:3];
    [e setTexture:n atIndex:4];
    [e setTexture:m atIndex:5];
    [e setTexture:gl atIndex:6];
    [e setBytes:&w length:sizeof w atIndex:0];
    [e setBytes:frame_lights length:sizeof frame_lights atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake((z.width + 7) / 8, (z.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    wet_normals = n, wet_amounts = m, wet_glints = gl;
    return 1;
}

// --- temporal anti-aliasing --------------------------------------------------------------
//
// The anti-aliasing: MetalFX's temporal scaler at the back buffer's own size (there is no
// multisampling), or with upscaling (world_res) from the world view's smaller one up to
// it. Each frame the world view's draws move by a
// different fraction of a pixel (a Halton 2,3 pattern of 8, added to D3D9's half-pixel
// offset in d3d_vs_params.inv_viewport), and the scaler blends the frame with the ones
// before it, following motion vectors. Those are the camera's alone (taa_motion): each
// pixel's depth taken back to a position with this frame's view-projection and forward
// with the last one's, so moving characters and props are blended as if they stood still.
// The camera is the view-projection most of the world view's draws without bones used
// (taa_note_camera): the map's brushes all share it, while each prop carries its own model
// transform. post_run makes the motion vectors and a copy of the depth (the game may clear
// its own before the view model); the next pass on the back buffer, once the effects are
// drawn in, runs the scaler on the result and copies it back (taa_resolve), so the view
// model and HUD stay out of it. The history is dropped after a frame without a world view,
// on a size change and when the camera cuts. The offset spans half a pixel by default: the
// scaler does not quite settle a full pixel's on thin, bright things (bottles shimmered).
// BL_TAA_JITTER=n sets the span (1: a whole pixel, 0: none); negative flips the sign of
// the offset handed to MetalFX (for testing which way it wants it).

#define TAA_CAMS 16
static struct { float m[4][4]; int n; unsigned last; } taa_cams[TAA_CAMS];  // last: when last drawn with
static unsigned taa_cam_seq;
static int taa_ncams, taa_reset = 1, taa_done, taa_have_prev;
static double taa_prev[4][4];  // the last resolved frame's view-projection
static unsigned taa_phase;
static float taa_jitter_sign;
static id<MTL4FXTemporalScaler> taa_scaler;
static id<MTLTexture> taa_in, taa_out, taa_mv, taa_z;
// BL_TAA_DUMP: this frame's occlusion, contact shadows, object shadows, reflections and
// bounced light (post_run), nil for those off.
static id<MTLTexture> taa_fx[5];
static id<MTLBuffer> taa_bad;  // the scaler's input pixels not finite (taa_clean), logged every 100 frames
static unsigned long taa_own, taa_own_rigid;  // the draws given their own motion (motion_run), likewise

// A MetalFX scaler or interpolator being replaced: held until no frame that used it can
// still be on the GPU (Metal 4 command buffers keep nothing alive), then let go.
static void fx_retire(id old)
{
    static __strong id held[8];
    static unsigned long held_at[8];
    // With nil (each frame, taa_frame_end) only the ones past their time are let go, so the
    // last one retired does not keep its window-sized textures until the next change.
    int at = 0;
    for (int i = 0; i < 8; i++) {
        if (held[i] && frames - held_at[i] > FRAMES_IN_FLIGHT + 1) held[i] = nil;
        if (held[at] && (!held[i] || held_at[i] < held_at[at])) at = i;
    }
    if (!old) return;
    held[at] = old, held_at[at] = frames;
}

static void taa_note_camera(const float r8[4], const float r9[4], const float r10[4], const float r11[4], float clip_y)
{
    float m[4][4];
    memcpy(m[0], r8, sizeof m[0]);
    for (int k = 0; k < 4; k++) m[1][k] = r9[k] * clip_y;
    memcpy(m[2], r10, sizeof m[2]);
    memcpy(m[3], r11, sizeof m[3]);
    taa_cam_seq++;
    for (int i = 0; i < taa_ncams; i++)
        if (!memcmp(taa_cams[i].m, m, sizeof m)) {
            taa_cams[i].n++, taa_cams[i].last = taa_cam_seq;
            return;
        }
    if (taa_ncams < TAA_CAMS)
        memcpy(taa_cams[taa_ncams].m, m, sizeof m), taa_cams[taa_ncams].last = taa_cam_seq, taa_cams[taa_ncams++].n = 1;
}

// The world view's camera among those noted this frame, with its place in `pos` (-1 for
// none). The matrices within 64 units of each other count as one camera (the brushes' and
// those of props at the origin). Not simply the one with the most draws: a map's 3D sky
// (its small copy of the city, drawn first with its own camera and no depth clear after
// it) can have far more than the street itself (66 to 12 on sm_hub_2's), and with the
// sky's camera taken, note_projection turned the world's draws away, so the effects and
// the TAA did not run at all there. So of the cameras with at least 8 draws or a quarter
// of them, the one drawn with last; a prop drawn in its own space has too few to count.
// Its matrix is the one of that camera's with the most draws.
static int taa_world_cam(float pos[3])
{
    float at[TAA_CAMS][3];
    int n[TAA_CAMS], total = 0, best = -1;
    unsigned last[TAA_CAMS];
    for (int i = 0; i < taa_ncams; i++) rows_camera(taa_cams[i].m[0], taa_cams[i].m[1], taa_cams[i].m[3], at[i]);
    for (int i = 0; i < taa_ncams; i++) {
        n[i] = 0, last[i] = 0;
        for (int j = 0; j < taa_ncams; j++) {
            float dx = at[i][0] - at[j][0], dy = at[i][1] - at[j][1], dz = at[i][2] - at[j][2];
            if (dx * dx + dy * dy + dz * dz < 64.0f * 64.0f) {
                n[i] += taa_cams[j].n;
                if (taa_cams[j].last > last[i]) last[i] = taa_cams[j].last;
            }
        }
        total += taa_cams[i].n;
    }
    for (int i = 0; i < taa_ncams; i++)
        if ((n[i] >= 8 || 4 * n[i] >= total) && (best < 0 || last[i] > last[best] || (last[i] == last[best] && taa_cams[i].n > taa_cams[best].n)))
            best = i;
    if (best >= 0 && pos) memcpy(pos, at[best], sizeof at[best]);
    return best;
}

// A depth clear on the back buffer before the world view (after a sky box) starts over.
static void taa_forget_camera(void) { taa_ncams = 0; }

static int invert4d(const double m[4][4], double out[4][4])
{
    double a[4][8];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 8; j++) a[i][j] = j < 4 ? m[i][j] : (j - 4 == i);
    for (int c = 0; c < 4; c++) {
        int p = c;
        for (int i = c + 1; i < 4; i++)
            if (fabs(a[i][c]) > fabs(a[p][c])) p = i;
        if (fabs(a[p][c]) < 1e-15) return 0;
        for (int j = 0; j < 8; j++) {
            double t = a[c][j];
            a[c][j] = a[p][j], a[p][j] = t;
        }
        double d = 1 / a[c][c];
        for (int j = 0; j < 8; j++) a[c][j] *= d;
        for (int i = 0; i < 4; i++) {
            if (i == c) continue;
            double f = a[i][c];
            for (int j = 0; j < 8; j++) a[i][j] -= f * a[c][j];
        }
    }
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) out[i][j] = a[i][j + 4];
    return 1;
}

static float halton(unsigned i, unsigned b)
{
    float f = 1, r = 0;
    for (; i; i /= b) f /= (float)b, r += f * (float)(i % b);
    return r;
}

// --- FSR 4 (FSR4Metal) ---
// AMD's FSR 4 in MetalFX's place when the Video tab's Upscaler says so. FSR4Metal is
// built into the game (link_boot.sh, from third_party/fsr4metal) and its model copied to
// build/fsr4_assets, beside the game's tests folder. Neither is part of this repository or
// of the runtime library: FSR4Metal's code is GPL and its model is under AMD's driver
// licence, so a game linked without it has these functions null (weak, link_boot.sh's -U)
// and offers no FSR 4. It takes the same picture, depth, motion vectors and offset as
// MetalFX's scaler (taa_resolve) and writes the window-sized picture.
#if __has_include("../../third_party/fsr4metal/include/FSR4Metal.h")
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"  // its header marks only some pointers
#import "../../third_party/fsr4metal/include/FSR4Metal.h"
#pragma clang diagnostic pop
#else
typedef struct FSR4MtlContext FSR4MtlContext;
typedef struct {
    __unsafe_unretained id<MTLTexture> color, motion, depth, output;
    uint32_t renderWidth, renderHeight;
    float jitterX, jitterY, motionScaleX, motionScaleY, preExposure, sharpness;
    bool sharpen, reset, depthReversed, autoExposure;
} FSR4MtlDispatch;  // as FSR4Metal.h declares it (used only when FSR4Metal is absent)
#endif
extern FSR4MtlContext *fsr4mtl_create(id<MTLDevice>, const char *, const char **) __attribute__((weak_import));
extern bool fsr4mtl_encode(FSR4MtlContext *, id<MTL4CommandBuffer>, const FSR4MtlDispatch *) __attribute__((weak_import));
extern const char *fsr4mtl_error(const FSR4MtlContext *) __attribute__((weak_import));
extern const char *fsr4mtl_describe(const FSR4MtlContext *) __attribute__((weak_import));
static FSR4MtlContext *fsr4;
#define fsr4_encode fsr4mtl_encode
#define fsr4_error fsr4mtl_error

// Whether this build of the game has the upscaler at all (FSR 4 and MTSR are optional parts):
// the options list only those.
int bl_upscaler_built(int value)
{
    return value == UPSCALER_FSR4 ? fsr4mtl_create != NULL : value == UPSCALER_MTSR ? bl_mtsr_create != NULL : 1;
}

// Sets FSR 4 up; 0 with why filled when it can't be.
static int fsr4_try(char *why, size_t n)
{
    if (fsr4) return 1;
    if (!fsr4mtl_create) return snprintf(why, n, "this game was built without it (no third_party/fsr4metal)"), 0;
    char exe[1024];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) != 0) return snprintf(why, n, "no path to the game"), 0;
    NSString *dir = [[@(exe) stringByAppendingPathComponent:@"../../fsr4_assets"] stringByStandardizingPath];
    const char *err = NULL;
    fsr4 = fsr4mtl_create(mtl, dir.fileSystemRepresentation, &err);
    if (!fsr4) return snprintf(why, n, "%s (%s)", err ? err : "no context", dir.fileSystemRepresentation), 0;
    fprintf(stderr, "[metal] FSR 4: built in, model from %s, %s\n", dir.fileSystemRepresentation, fsr4mtl_describe(fsr4));
    return 1;
}

// FSR 4 is the choice but can't run: the game stops (no fallback), but the saved choice
// goes back to MetalFX first, so the next start isn't stopped the same way.
static _Noreturn void fsr4_fail(const char *why)
{
    bl_reg_set_dword(EFFECT_KEY, UPSCALER_KEY_VALUE, UPSCALER_METALFX);
    bl_fatal("FSR 4: %s. The Upscaler is set back to MetalFX for the next start%s", why,
             getenv("BL_UPSCALER") ? " (BL_UPSCALER still asks for FSR 4)" : "");
}

// FSR 4's textures for a w x h picture brought to ow x oh (taa_setup's, with an output it
// can write).
static void fsr4_setup(NSUInteger w, NSUInteger h, NSUInteger ow, NSUInteger oh)
{
    char why[1400];
    if (!fsr4_try(why, sizeof why)) fsr4_fail(why);
    if (ow > FSR4_MAX_W || oh > FSR4_MAX_H) {
        snprintf(why, sizeof why, "the window is %lux%lu, more than the %dx%d it can make", (unsigned long)ow,
                 (unsigned long)oh, FSR4_MAX_W, FSR4_MAX_H);
        fsr4_fail(why);
    }
    MTLPixelFormat pf[4] = {MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRG16Float,
                            MTLPixelFormatDepth32Float};
    id<MTLTexture> __strong *t[4] = {&taa_in, &taa_out, &taa_mv, &taa_z};
    static NSString *const labels[4] = {@"FSR 4 input", @"FSR 4 output", @"FSR 4 motion", @"FSR 4 depth"};
    for (int i = 0; i < 4; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf[i] width:i == 1 ? ow : w
                                                                                     height:i == 1 ? oh : h
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (i == 1 ? MTLTextureUsageShaderWrite : 0);
        td.storageMode = MTLStorageModePrivate;
        *t[i] = [mtl newTextureWithDescriptor:td];
        (*t[i]).label = labels[i];
    }
    taa_reset = 1;
    fprintf(stderr, "[metal] TAA: FSR 4, %lux%lu to %lux%lu\n", (unsigned long)w, (unsigned long)h, (unsigned long)ow,
            (unsigned long)oh);
}

#include "fsr3_native.inc"  // FSR 3 at native resolution: the anti-aliasing with Upscaler None

// --- MTSR ---
// Temporal super resolution (../MTSR, beside native/) in MetalFX's place when the Video
// tab's Upscaler says so. Built into the game through mtsr_glue.mm (link_boot.sh), its
// functions null without it. It takes the same picture, depth, motion vectors and offset as
// the others, and the see-through draws' reactive mask as FSR 3 does (none drawn this
// frame: mtsr_no_mask, all 0).
struct bl_mtsr_frame {  // as mtsr_glue.mm declares it
    __unsafe_unretained id<MTLTexture> color, depth, motion, reactive, output;
    uint32_t render_w, render_h;
    float jitter_x, jitter_y, motion_scale_x, motion_scale_y, near_z, far_z, sharpness;
    bool reset;
};
extern void bl_mtsr_encode(id, id<MTL4CommandBuffer>, const struct bl_mtsr_frame *) __attribute__((weak_import));
static id mtsr;
static id<MTLTexture> mtsr_no_mask;

// MTSR's upscaler and textures for a w x h picture brought to ow x oh (taa_setup's). If it
// can't be made the game stops (no fallback), the saved choice set back to MetalFX first.
static void mtsr_setup(NSUInteger w, NSUInteger h, NSUInteger ow, NSUInteger oh)
{
    fx_retire(mtsr);
    mtsr = nil;
    char why[2048] = "this game was built without it (no ../MTSR)";
    static id<MTL4Compiler> compiler;
    if (!compiler) compiler = [mtl newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    if (bl_mtsr_create)
        mtsr = bl_mtsr_create(mtl, compiler, (uint32_t)w, (uint32_t)h, (uint32_t)ow, (uint32_t)oh, FRAMES_IN_FLIGHT, why,
                              sizeof why);
    if (!mtsr) {
        bl_reg_set_dword(EFFECT_KEY, UPSCALER_KEY_VALUE, UPSCALER_METALFX);
        bl_fatal("MTSR: %s. The Upscaler is set back to MetalFX for the next start%s", why,
                 getenv("BL_UPSCALER") ? " (BL_UPSCALER still asks for MTSR)" : "");
    }
    MTLPixelFormat pf[5] = {MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRG16Float,
                            MTLPixelFormatDepth32Float, REACTIVE_FORMAT};
    id<MTLTexture> __strong *t[5] = {&taa_in, &taa_out, &taa_mv, &taa_z, &mtsr_no_mask};
    static NSString *const labels[5] = {@"MTSR input", @"MTSR output", @"MTSR motion", @"MTSR depth", @"MTSR no mask"};
    for (int i = 0; i < 5; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf[i] width:i == 1 ? ow : w
                                                                                     height:i == 1 ? oh : h
                                                                                  mipmapped:NO];
        td.usage = i == 4 ? MTLTextureUsageShaderRead
                          : MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (i == 1 ? MTLTextureUsageShaderWrite : 0);
        td.storageMode = i == 4 ? MTLStorageModeShared : MTLStorageModePrivate;
        *t[i] = [mtl newTextureWithDescriptor:td];
        (*t[i]).label = labels[i];
    }
    NSMutableData *zero = [NSMutableData dataWithLength:w * h];
    [mtsr_no_mask replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:zero.bytes bytesPerRow:w];
    taa_reset = 1;
    fprintf(stderr, "[metal] TAA: MTSR, %lux%lu to %lux%lu\n", (unsigned long)w, (unsigned long)h, (unsigned long)ow,
            (unsigned long)oh);
}

// taa_resolve's for MTSR: taa_in, taa_mv and taa_z (filled) into taa_out.
static void mtsr_encode(NSUInteger w, NSUInteger h, float jx, float jy)
{
    id<MTLTexture> r = reactive_frame == frames ? reactive_texture(taa_in) : nil;
    if (!r || r.width != w || r.height != h) r = mtsr_no_mask;
    mtl4_track(r), mtl4_track(mtsr_no_mask);
    // The game's depth d = alpha + beta / w (0 near, 1 far): near where d is 0, far where it is
    // 1 (none, 0, when alpha is 1).
    float a = view_proj.alpha, b = view_proj.beta;
    float near_z = a != 0 ? -b / a : 0, far_z = a != 1 ? b / (1 - a) : 0;
    // MTSR's offset is in pixels, y down: the opposite of MetalFX's. Its sharpening with the
    // options' Sharpening box (its own outline smoothing runs either way).
    struct bl_mtsr_frame f = {taa_in, taa_z, taa_mv, r, taa_out, (uint32_t)w, (uint32_t)h, -jx, -jy, (float)w, (float)h,
                              near_z, far_z, env_sharpen ? 0.5f : 0, taa_reset != 0};
    bl_mtsr_encode(mtsr, command_buffer(), &f);
}

// The scaler and its textures for a w x h picture brought to ow x oh (the same size
// unless upscaling).
static void taa_setup(NSUInteger w, NSUInteger h, NSUInteger ow, NSUInteger oh)
{
    static int made_for = -1;  // the upscaler the textures were made for
    if (taa_in && taa_in.width == w && taa_in.height == h && taa_out.width == ow && taa_out.height == oh &&
        made_for == upscaler)
        return;
    made_for = upscaler;
    fx_retire(taa_scaler);
    taa_scaler = nil;
    if (upscaler != UPSCALER_MTSR) fx_retire(mtsr), mtsr = nil;
    if (upscaler == UPSCALER_FSR4) {
        fsr4_setup(w, h, ow, oh);
        return;
    }
    if (upscaler == UPSCALER_NONE) {
        fsr3_setup(w, h);
        return;
    }
    if (upscaler == UPSCALER_MTSR) {
        mtsr_setup(w, h, ow, oh);
        return;
    }
    MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
    d.colorTextureFormat = d.outputTextureFormat = MTLPixelFormatRGBA16Float;
    d.depthTextureFormat = MTLPixelFormatDepth32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.inputWidth = w, d.outputWidth = ow;
    d.inputHeight = h, d.outputHeight = oh;
    static id<MTL4Compiler> compiler;
    if (!compiler) compiler = [mtl newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    taa_scaler = [d newTemporalScalerWithDevice:mtl compiler:compiler];
    taa_scaler.fence = mtl4_fence();  // in order with the passes around it
    if (!taa_scaler) bl_fatal("TAA: MetalFX made no temporal scaler for %lux%lu", (unsigned long)w, (unsigned long)h);
    MTLTextureUsage usage[4] = {taa_scaler.colorTextureUsage, taa_scaler.outputTextureUsage,
                                taa_scaler.motionTextureUsage, taa_scaler.depthTextureUsage};
    MTLPixelFormat pf[4] = {MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRG16Float,
                            MTLPixelFormatDepth32Float};
    id<MTLTexture> __strong *t[4] = {&taa_in, &taa_out, &taa_mv, &taa_z};
    static NSString *const labels[4] = {@"TAA input", @"TAA output", @"TAA motion", @"TAA depth"};
    for (int i = 0; i < 4; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf[i] width:i == 1 ? ow : w
                                                                                     height:i == 1 ? oh : h
                                                                                  mipmapped:NO];
        td.usage = usage[i] | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        *t[i] = [mtl newTextureWithDescriptor:td];
        (*t[i]).label = labels[i];
    }
    // Run once on cleared textures, then again with the whole picture moving: the first
    // frame the scaler gets motion that isn't a cut makes it load a Neural Engine program,
    // which held that frame's present up by about 20 ms (the first quick turn in a street).
    // Here it costs the first world frame, which loading makes long anyway.
    taa_reset = 1;
    fprintf(stderr, "[metal] TAA: MetalFX temporal scaler, %lux%lu to %lux%lu\n", (unsigned long)w, (unsigned long)h,
            (unsigned long)ow, (unsigned long)oh);
}

static NSString *const taa_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct TP { float4x4 reproj; float2 size, offset; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "struct TO { float2 motion [[color(0)]]; float depth [[depth(any)]]; };\n"
     "vertex V taa_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     // The pixel's place without this frame's offset (`offset`, what the vertex shaders
     // added), taken to the last frame's clip space: the motion vector points there, in
     // texture coordinates (scaled to pixels by the scaler).
     "fragment TO taa_motion(V in [[stage_in]], depth2d<float> z [[texture(0)]], constant TP &p [[buffer(0)]]) {\n"
     "    float d = z.read(uint2(in.pos.xy));\n"
     "    float2 ndc = float2(in.pos.x / p.size.x * 2.0 - 1.0, 1.0 - in.pos.y / p.size.y * 2.0) - p.offset;\n"
     "    float4 q = p.reproj * float4(ndc, d, 1.0);\n"
     "    float2 prev = q.w > 1e-6 ? q.xy / q.w : ndc;\n"
     "    TO o; o.motion = (prev - ndc) * float2(0.5, -0.5); o.depth = d; return o; }\n"
     // The picture into the scaler's input with a colour that is not finite made black, as
     // such a pixel spreads through its history as a black blotch; counted in `bad`. Below
     // 0 down to -1 stays: with HDR those are the colours outside sRGB (post_apply).
     "fragment float4 taa_clean(V in [[stage_in]], texture2d<float> t [[texture(0)]],\n"
     "                          device atomic_uint *bad [[buffer(0)]]) {\n"
     "    float4 c = t.read(uint2(in.pos.xy));\n"
     "    if (any(!isfinite(c))) atomic_fetch_add_explicit(&bad[0], 1u, memory_order_relaxed);\n"
     "    c = select(c, float4(0.0), !isfinite(c));\n"
     "    return float4(clamp(c.rgb, -1.0, 65000.0), c.a); }\n"
     // BL_TAA_DUMP: the motion as a picture, grey for none, 16 pixels of motion to full red
     // or green either way.
     "fragment float4 taa_mv_show(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
     "    float2 m = t.read(uint2(in.pos.xy)).xy * float2(t.get_width(), t.get_height());\n"
     "    return float4(saturate(0.5 + m / 32.0), 0.5, 1.0); }\n"
     // The scaler's picture back into the back buffer, colour only (taa_resolve), sharpened
     // when `sharpen` (0..1) is above 0: contrast adaptive like AMD's CAS, from the four
     // neighbours, less where they already differ a lot and not at all past white (HDR). On
     // the brightness alone, the colour scaled with it: sharpened a channel at a time, a thin
     // dark line over a bright yellow haze (power lines) lost more red and green than blue
     // and turned purple.
     "fragment float4 taa_copy(V in [[stage_in]], texture2d<float> t [[texture(0)]],\n"
     "                         constant float &sharpen [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy), m = int2(t.get_width(), t.get_height()) - 1;\n"
     "    float4 c = t.read(uint2(p));\n"
     "    if (sharpen <= 0.0) return c;\n"
     "    const float3 Y = float3(0.2126, 0.7152, 0.0722);\n"
     "    float n = dot(t.read(uint2(clamp(p - int2(0, 1), int2(0), m))).rgb, Y);\n"
     "    float w = dot(t.read(uint2(clamp(p - int2(1, 0), int2(0), m))).rgb, Y);\n"
     "    float e = dot(t.read(uint2(clamp(p + int2(1, 0), int2(0), m))).rgb, Y);\n"
     "    float s = dot(t.read(uint2(clamp(p + int2(0, 1), int2(0), m))).rgb, Y);\n"
     "    float y = dot(c.rgb, Y);\n"
     "    float mn = min(min(min(n, w), min(e, s)), y), mx = max(max(max(n, w), max(e, s)), y);\n"
     "    float k = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4))) * (-1.0 / mix(8.0, 5.0, sharpen));\n"
     "    float ys = max(((n + w + e + s) * k + y) / (1.0 + 4.0 * k), 0.0);\n"
     "    return float4(y > 1e-4 ? c.rgb * min(ys / y, 2.0) : c.rgb, c.a); }\n"
     // Upscaling: the world view's depth (nearest) into the window-sized depth buffer, for
     // the view model drawn after it (world_up).
     "struct DO { float depth [[depth(any)]]; };\n"
     "fragment DO taa_depth_up(V in [[stage_in]], depth2d<float> z [[texture(0)]], constant float2 &k [[buffer(0)]]) {\n"
     "    uint2 m = uint2(z.get_width(), z.get_height()) - 1;\n"
     "    DO o; o.depth = z.read(min(uint2(in.pos.xy * k), m)); return o; }\n";

// kind 0: the motion vectors and depth copy; 1: the copy back into a `color` target;
// 2: the world view's depth into a `color` (here a depth and stencil) target.
static id<MTLRenderPipelineState> taa_pipeline(int kind, MTLPixelFormat color)
{
    static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *cache;
    static id<MTLLibrary> lib;
    if (!cache) {
        cache = [NSMutableDictionary new];
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:taa_source options:nil error:&error];
        if (!lib) bl_fatal("TAA shader: %s", error.localizedDescription.UTF8String);
    }
    NSNumber *key = @(color * 8 + (NSUInteger)kind);
    id<MTLRenderPipelineState> p = cache[key];
    if (p) return p;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    static NSString *const names[5] = {@"taa_motion", @"taa_copy", @"taa_depth_up", @"taa_clean", @"taa_mv_show"};
    d.vertexFunction = [lib newFunctionWithName:@"taa_vs"];
    d.fragmentFunction = [lib newFunctionWithName:names[kind]];
    if (kind == 2) {
        d.depthAttachmentPixelFormat = color;
        if (color == MTLPixelFormatDepth32Float_Stencil8) d.stencilAttachmentPixelFormat = color;
    } else {
        d.colorAttachments[0].pixelFormat = color;
    }
    if (kind == 1) d.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    else if (kind == 0) d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    NSError *error = nil;
    p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("TAA pipeline: %s", error.localizedDescription.UTF8String);
    cache[key] = p;
    return p;
}

// From post_run, with the world view's depth (single-sampled) and size, and the window's;
// 0 when this frame has no camera to go by.
// From taa_motion, in its pass: the characters and moving objects noted this frame
// (BLMotionDraw) drawn again, each pixel's motion from its two clip positions, where the view depth is within
// 2 units and 2% of what the frame drew there (they are drawn flat here, tessellated in
// the frame, and without alpha test).
static void motion_run(BLRender *e, id<MTLTexture> depth, NSUInteger w, NSUInteger h)
{
    NSArray<BLMotionDraw *> *list = motion_draws;
    motion_draws = nil;
    if (!list.count) return;
    static id<MTLFunction> fs;
    static id<MTLDepthStencilState> keep;
    static NSMutableDictionary<NSData *, id> *pipes;
    if (!fs) {
        NSString *src =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct MI { float4 pos [[position]]; float4 mc [[user(mc)]]; float4 mp [[user(mp)]]; };\n"
             "fragment float4 motion_fs(MI in [[stage_in]], depth2d<float> z [[texture(0)]],\n"
             "                          constant float2 &k [[buffer(0)]]) {\n"
             "    float w0 = k.y / (z.read(uint2(in.pos.xy)) - k.x), w1 = k.y / (in.pos.z - k.x);\n"
             "    if (!(abs(w0 - w1) < 2.0 + 0.02 * abs(w1)) || in.mp.w <= 1e-4 || in.mc.w <= 1e-4) discard_fragment();\n"
             "    float2 m = (in.mp.xy / in.mp.w - in.mc.xy / in.mc.w) * float2(0.5, -0.5);\n"
             "    if (any(!isfinite(m))) discard_fragment();\n"
             "    return float4(m, 0.0, 0.0); }\n";
        NSError *error = nil;
        id<MTLLibrary> lib = [mtl newLibraryWithSource:src options:nil error:&error];
        if (!lib) bl_fatal("motion shader: %s", error.localizedDescription.UTF8String);
        fs = [lib newFunctionWithName:@"motion_fs"];
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = NO;
        keep = [mtl newDepthStencilStateWithDescriptor:dd];
        pipes = [NSMutableDictionary new];
    }
    [e setDepthStencilState:keep];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, w, h}];
    [e setFragmentTexture:depth atIndex:0];
    float k[2] = {view_proj.alpha, view_proj.beta};
    [e setFragmentBytes:k length:sizeof k atIndex:0];
    [e setVertexBuffer:zero_buffer offset:0 atIndex:16];
    unsigned long drawn = 0, rigid = 0;
    for (BLMotionDraw *m in list) {
        struct pipe_key pk;
        memset(&pk, 0, sizeof pk);
        pk.vs = m->key.vs, pk.vsv = m->key.vsv;
        pk.vsv.motion = 1, pk.vsv.smooth_normal = 0, pk.vsv.tess = 0;
        memcpy(pk.attr, m->key.attr, sizeof pk.attr);
        memcpy(pk.stride, m->key.stride, sizeof pk.stride);
        memcpy(pk.constant, m->key.constant, sizeof pk.constant);
        NSData *kd = [NSData dataWithBytes:&pk length:sizeof pk];
        id p = pipes[kd];
        if (!p) {
            unsigned long waiting = frame_waiting;
            id<MTLFunction> vf = shader_function(m->vs, &pk.vsv);
            if (!vf && frame_waiting != waiting) continue;  // built in the background
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vf;
            d.fragmentFunction = fs;
            d.vertexDescriptor = vertex_descriptor(&pk);
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRG16Float;
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            NSError *error = nil;
            p = vf ? [mtl newRenderPipelineStateWithDescriptor:d error:&error] : nil;
            if (!p) fprintf(stderr, "[metal] TAA: an own motion pipeline failed: %s\n",
                            error ? error.localizedDescription.UTF8String : "the shader does not compile");
            pipes[kd] = p ? p : [NSNull null];
        }
        if (p == [NSNull null]) continue;
        [e setRenderPipelineState:p];
        for (int b = 0; b < 16; b++)
            if (m->vb[b]) [e setVertexBuffer:m->vb[b] offset:m->vo[b] atIndex:(NSUInteger)b];
        [e setVertexBytes:m->c.bytes length:m->c.length atIndex:20];
        [e setVertexBytes:&m->vp length:sizeof m->vp atIndex:21];
        [e setVertexBytes:m->cp.bytes length:m->cp.length atIndex:26];
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:m->ic indexType:m->it indexBuffer:m->ib
               indexBufferOffset:m->io instanceCount:1 baseVertex:m->bv baseInstance:0];
        drawn++, rigid += m->rigid;
    }
    taa_own += drawn, taa_own_rigid += rigid;
    if (drawn && !motion_shown++) fprintf(stderr, "[metal] TAA: own motion, %lu draws\n", drawn);
    static unsigned long rigid_shown;
    if (rigid && !rigid_shown++) fprintf(stderr, "[metal] TAA: moving objects' own motion, %lu draws\n", rigid);
}

// Between frames: this frame's draws become last frame's (BLMotionDraw).
static void motion_frame_end(void)
{
    motion_last = motion_seen;
    motion_seen = [NSMutableDictionary new];
    rigid_last = rigid_seen;
    rigid_seen = [NSMutableDictionary new];
    [motion_count removeAllObjects];
    motion_draws = nil;
    motion_now = nil;
}

static int taa_motion(id<MTLTexture> depth, NSUInteger w, NSUInteger h, NSUInteger ow, NSUInteger oh)
{
    int best = taa_world_cam(NULL);
    if (best < 0 || taa_cams[best].n < 2) return 0;
    if (world_after_menu && taa_in) {  // its history starts again on the next frame
        taa_reset = 1;
        return 0;
    }
    taa_setup(w, h, ow, oh);
    double cur[4][4], inv[4][4], reproj[4][4];
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) cur[i][k] = taa_cams[best].m[i][k];
    if (!invert4d(cur, inv)) return 0;
    // A cut: the view turned by more than about 25 degrees, the camera jumped more than 64
    // units (its position: where x, y and w are all 0) or the field of view changed.
    int cut = !taa_have_prev;
    if (!cut) {
        double cp[2][3], fw[2][3], zoom[2];
        double inv_prev[4][4];
        if (!invert4d(taa_prev, inv_prev)) cut = 1;
        const double(*m[2])[4] = {taa_prev, cur}, (*mi[2])[4] = {inv_prev, inv};
        for (int f = 0; f < 2 && !cut; f++) {
            double hw = mi[f][3][2], lw = 0, lx = 0;
            for (int k = 0; k < 3; k++) cp[f][k] = hw != 0 ? mi[f][k][2] / hw : 0;
            for (int k = 0; k < 3; k++) lw += m[f][3][k] * m[f][3][k], lx += m[f][0][k] * m[f][0][k];
            for (int k = 0; k < 3; k++) fw[f][k] = lw > 0 ? m[f][3][k] / sqrt(lw) : 0;
            zoom[f] = lw > 0 ? sqrt(lx / lw) : 0;
        }
        if (!cut) {
            double dot = fw[0][0] * fw[1][0] + fw[0][1] * fw[1][1] + fw[0][2] * fw[1][2];
            double dx = cp[0][0] - cp[1][0], dy = cp[0][1] - cp[1][1], dz = cp[0][2] - cp[1][2];
            cut = dot < 0.9 || dx * dx + dy * dy + dz * dz > 64.0 * 64.0 || fabs(zoom[0] - zoom[1]) > 0.01 * zoom[1];
        }
    }
    const double(*from)[4] = cut ? cur : taa_prev;
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) {
            double v = 0;
            for (int j = 0; j < 4; j++) v += from[i][j] * inv[j][k];
            reproj[i][k] = v;
        }
    struct { float reproj[4][4]; float size[2], offset[2]; } p;
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) p.reproj[k][i] = (float)reproj[i][k];  // columns
    p.size[0] = (float)w, p.size[1] = (float)h;
    p.offset[0] = (1 + 2 * taa_jitter[0]) / (float)w, p.offset[1] = -(1 + 2 * taa_jitter[1]) / (float)h;
    memcpy(ssr_reproj.reproj, p.reproj, sizeof p.reproj), memcpy(ssr_reproj.offset, p.offset, sizeof p.offset);
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = taa_mv;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = taa_z;
    rp.depthAttachment.loadAction = MTLLoadActionDontCare;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:taa_pipeline(0, MTLPixelFormatRG16Float)];
    static id<MTLDepthStencilState> always;
    if (!always) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = YES;
        always = [mtl newDepthStencilStateWithDescriptor:dd];
    }
    [e setDepthStencilState:always];
    [e setFragmentTexture:depth atIndex:0];
    [e setFragmentBytes:&p length:sizeof p atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    if (!cut) motion_run(e, depth, w, h);
    [e endEncoding];
    memcpy(taa_prev, cur, sizeof taa_prev);
    taa_have_prev = 1;
    if (cut) taa_reset = 1;
    return 1;
}

// From world_up, on the back buffer's texture once the effects are drawn in (the world
// view's smaller one when upscaling), into `out` (the back buffer's window-sized one); 0
// when the scaler is not made for these sizes (the setting changed since post_run).
static int taa_resolve(id<MTLTexture> color, id<MTLTexture> out)
{
    NSUInteger w = color.width, h = color.height;
    int fsr = upscaler == UPSCALER_FSR4, none = upscaler == UPSCALER_NONE, ms = upscaler == UPSCALER_MTSR;
    NSUInteger ow = none ? w : out.width, oh = none ? h : out.height;
    if ((fsr ? !fsr4 : none ? fsr3.w != w || fsr3.h != h : ms ? !mtsr : !taa_scaler) || taa_in.width != w || taa_in.height != h || taa_out.width != ow ||
        taa_out.height != oh)
        return 0;
    uint32_t r[4] = {0, 0, (uint32_t)w, (uint32_t)h};
    if (!taa_bad) {
        taa_bad = [mtl newBufferWithLength:8 options:MTLResourceStorageModeShared];
        memset(taa_bad.contents, 0, 8);
    }
    MTL4RenderPassDescriptor *cp = [MTL4RenderPassDescriptor new];
    cp.colorAttachments[0].texture = taa_in;
    cp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    cp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *ce = stat_render(cp, __func__);
    [ce setRenderPipelineState:taa_pipeline(3, taa_in.pixelFormat)];
    [ce setFragmentTexture:color atIndex:0];
    [ce setFragmentBuffer:taa_bad offset:0 atIndex:0];
    [ce drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [ce endEncoding];
    mtl4_track(taa_in), mtl4_track(taa_z), mtl4_track(taa_mv), mtl4_track(taa_out);
    if (fsr) {
        // The options' Sharpening box turns FSR 4's own sharpening off too.
        float rcas = env_sharpen ? fsr4_sharpness : 0;
        FSR4MtlDispatch f = {taa_in, taa_mv, taa_z, taa_out, (uint32_t)w, (uint32_t)h,
                             taa_jitter_sign * taa_jitter[0], taa_jitter_sign * taa_jitter[1], (float)w, (float)h,
                             1, rcas, rcas > 0, taa_reset != 0, false, true};
        if (!fsr4_encode(fsr4, command_buffer(), &f)) bl_fatal("FSR 4: %s", fsr4_error(fsr4));
    } else if (none) {
        fsr3_encode(taa_out, taa_jitter_sign * taa_jitter[0], taa_jitter_sign * taa_jitter[1], taa_reset != 0);
    } else if (ms) {
        mtsr_encode(w, h, taa_jitter_sign * taa_jitter[0], taa_jitter_sign * taa_jitter[1]);
    } else {
        taa_scaler.colorTexture = taa_in;
        taa_scaler.depthTexture = taa_z;
        taa_scaler.motionTexture = taa_mv;
        taa_scaler.outputTexture = taa_out;
        taa_scaler.inputContentWidth = w;
        taa_scaler.inputContentHeight = h;
        taa_scaler.jitterOffsetX = taa_jitter_sign * taa_jitter[0];
        taa_scaler.jitterOffsetY = taa_jitter_sign * taa_jitter[1];
        taa_scaler.motionVectorScaleX = (float)w;
        taa_scaler.motionVectorScaleY = (float)h;
        taa_scaler.depthReversed = NO;
        taa_scaler.reset = taa_reset;
        [taa_scaler encodeToCommandBuffer:command_buffer()];
    }
    if (mblur_now) mblur_run(taa_out, taa_z);
    mblur_now = 0;
    // Colour only: the game never clears the back buffer, so its alpha (which the scaler
    // need not keep) stays the game's own for the next frame's draws. With None, into the
    // world view's own texture (the scaler has read it) and that stretched to `out`.
    id<MTLTexture> to = none && out != color ? color : out;
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = to;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:taa_pipeline(1, to.pixelFormat)];
    [e setFragmentTexture:taa_out atIndex:0];
    float sharpen = env_sharpen ? fminf(fmaxf(env_sharpen_strength, 0), 1) : 0;
    [e setFragmentBytes:&sharpen length:sizeof sharpen atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    if (to != out) {
        uint32_t wr[4] = {0, 0, (uint32_t)out.width, (uint32_t)out.height};
        stretch_draw(color, r, out, wr, 1);
    }
    taa_reset = 0, taa_done = 1;
    return 1;
}

// Upscaling: the world view's depth (nearest) into the window-sized depth buffer.
static void world_depth_up(id<MTLTexture> from, id<MTLTexture> to)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.depthAttachment.texture = to;
    rp.depthAttachment.loadAction = MTLLoadActionDontCare;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    if (to.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
        rp.stencilAttachment.texture = to;
        rp.stencilAttachment.loadAction = MTLLoadActionLoad;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:taa_pipeline(2, to.pixelFormat)];
    static id<MTLDepthStencilState> write;
    if (!write) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = YES;
        write = [mtl newDepthStencilStateWithDescriptor:dd];
    }
    [e setDepthStencilState:write];
    float k[2] = {(float)from.width / to.width, (float)from.height / to.height};
    [e setFragmentTexture:from atIndex:0];
    [e setFragmentBytes:k length:sizeof k atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// --- depth of field --------------------------------------------------------------------------
//
// BL_DOF (the Enhanced tab's "Depth of Field", default on). In play the focus is what lies
// in the middle of the screen (the mean of 5 x 5 points there in dioptres, eased over a few
// frames as an eye or a camera's autofocus refocuses), but never further than DOF_FAR world
// units, so the distance always softens. Only what lies behind the focus blurs: nothing
// from the focus to about its own distance again, then more up to ten times as far, to
// DOF_PLAY_MOST of the picture's height, twice that while the focus is within 100 units
// (looking at something close, as a lens at close range). Nothing in front blurs. In a
// conversation (while the dialogue screen paints, bl_dialog_focus) it turns over a third
// of a second into a film's close-up: the one spoken to sharp and what lies behind soft.
// That focus is the nearest thing in the middle of the picture (the camera frames the face
// there), followed over a few frames (dof_focus, one thread, into its buffer); that blur
// grows with how far behind the focus a pixel lies, up to DOF_MOST of the picture's height,
// a little for what is well in front. Either way: 40 taps on a disc
// (golden angle), turned per pixel and frame for the temporal scaler to smooth. A tap counts
// only if its own blur reaches the pixel, so the sharp face does not smear into the
// background, and bright taps count a little more, so lamps open into discs. It runs on the
// finished world view (dof_run, from pass()), before the scaler, view model and HUD.

#define DOF_MOST 0.009f
#define DOF_PLAY_MOST 0.004f
#define DOF_FAR 800.0f

__attribute__((weak)) float bl_dialog_focus(void);

static float dof_amount;  // 0..1, faded towards whether a conversation is up
static int dof_reset;     // the focus starts again (a new conversation)

// Once per world view (post_run): the fade, and whether the pass is due.
static void dof_step(void)
{
    int talking = env_dof && bl_dialog_focus && bl_dialog_focus() > 0;
    if (talking && dof_amount == 0) dof_reset = 1;
    dof_amount = talking ? fminf(dof_amount + 0.05f, 1) : fmaxf(dof_amount - 0.05f, 0);
    dof_now = env_dof;
}

// play_most: the most blur in play, in pixels; far: the furthest the focus goes in play.
struct dof_params { float alpha, beta, amount, most, size[2], frame, reset, play_most, far, pad[2]; };

static NSString *const dof_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct DP { float alpha, beta, amount, most; float2 size; float frame, reset, play_most, far, pad0, pad1; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V dof_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     "static float lin(constant DP &a, float z) { return a.beta / min(z - a.alpha, -1e-7); }\n"
     // The focus: the nearest of 9 x 9 points over the middle fifth across and third down,
     // eased towards from the last frame's.
     "kernel void dof_focus(depth2d<float> dt [[texture(0)]], device float *f [[buffer(0)]], constant DP &a [[buffer(1)]]) {\n"
     "    float n = 1e9;\n"
     "    for (int y = 0; y < 9; y++)\n"
     "        for (int x = 0; x < 9; x++) {\n"
     "            float2 u = float2(0.4 + 0.025 * float(x), 0.33 + 0.0417 * float(y));\n"
     "            n = min(n, lin(a, dt.read(uint2(u * a.size))));\n"
     "        }\n"
     "    f[0] = a.reset > 0.0 || f[0] <= 0.0 ? n : mix(f[0], n, 0.15);\n"
     // In play: the mean in dioptres of 5 x 5 points over the middle 6% across and 8% down.
     "    float dp = 0.0;\n"
     "    for (int y = 0; y < 5; y++)\n"
     "        for (int x = 0; x < 5; x++) {\n"
     "            float2 u = float2(0.47 + 0.015 * float(x), 0.46 + 0.02 * float(y));\n"
     "            dp += 1.0 / min(lin(a, dt.read(uint2(u * a.size))), 1e5);\n"
     "        }\n"
     "    dp /= 25.0;\n"
     "    f[1] = f[1] <= 0.0 ? 1.0 / dp : 1.0 / mix(1.0 / f[1], dp, 0.12); }\n"
     // The blur at view depth w, in pixels: play's (focus fp), the close-up's in a
     // conversation (focus ft), between them as it turns.
     "static float coc(constant DP &a, float fp, float ft, float w) {\n"
     "    float fe = min(fp, a.far);\n"
     "    float play = a.play_most * (1.0 + saturate(100.0 / fe)) * smoothstep(0.5, 0.9, 1.0 - fe / w);\n"
     "    float back = smoothstep(0.04, 0.55, 1.0 - ft / w), front = smoothstep(0.35, 1.5, ft / w - 1.0);\n"
     "    return mix(play, a.most * (back + 0.4 * front), a.amount); }\n"
     "fragment float4 dof_main(V in [[stage_in]], texture2d<float> src [[texture(0)]], depth2d<float> dt [[texture(1)]],\n"
     "                         const device float *f [[buffer(0)]], constant DP &a [[buffer(1)]]) {\n"
     "    constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "    constexpr sampler ps(filter::nearest, address::clamp_to_edge);\n"
     "    float2 p = in.pos.xy, inv = 1.0 / a.size;\n"
     "    float ft = f[0], fp = f[1];\n"
     "    float4 c0 = src.read(uint2(p));\n"
     "    float r0 = coc(a, fp, ft, lin(a, dt.read(uint2(p))));\n"
     "    if (!(r0 >= 0.5) || any(!isfinite(c0.rgb))) return c0;\n"
     "    float turn = 6.2831853 * fract(52.9829189 * fract(dot(p + a.frame * 5.588238, float2(0.06711056, 0.00583715))));\n"
     "    float3 sum = c0.rgb; float ws = 1.0;\n"
     "    for (int i = 0; i < 40; i++) {\n"
     "        float t = (float(i) + 0.5) / 40.0, ang = float(i) * 2.3999632 + turn;\n"
     "        float2 o = sqrt(t) * r0 * float2(cos(ang), sin(ang));\n"
     "        float2 uv = (p + o) * inv;\n"
     "        float r = coc(a, fp, ft, lin(a, dt.sample(ps, uv)));\n"
     "        float w = saturate(r - length(o) + 1.0);\n"
     "        float3 c = src.sample(ls, uv).rgb;\n"
     "        if (any(!isfinite(c)) || !(w > 0.0)) continue;\n"
     "        w *= 1.0 + 3.0 * saturate(dot(c, float3(0.2126, 0.7152, 0.0722)) - 0.7);\n"
     "        sum += c * w, ws += w;\n"
     "    }\n"
     "    return float4(sum / ws, c0.a); }\n";

static id<MTLLibrary> dof_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:dof_source options:nil error:&error];
        if (!lib) bl_fatal("depth of field shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// From pass(), on the pass that ends the world view: the picture copied, the focus found,
// the blurred picture drawn over it; then the pass reopened as it was.
static void dof_run(id<MTLTexture> color, id<MTLTexture> depth, MTL4RenderPassDescriptor *d)
{
    [enc endEncoding];
    static id<MTLBuffer> focus;
    if (!focus) {
        focus = [mtl newBufferWithLength:16 options:MTLResourceStorageModeShared];
        memset(focus.contents, 0, 16);
    }
    struct dof_params a = {view_proj.alpha, view_proj.beta, dof_amount, DOF_MOST * (float)color.height,
                           {(float)color.width, (float)color.height}, (float)(frames % 64), (float)dof_reset,
                           DOF_PLAY_MOST * (float)color.height, DOF_FAR};
    dof_reset = 0;
    id<MTLTexture> copy = ao_texture(28, color.pixelFormat, color.width, color.height);
    BLCompute *c = stat_compute("dof");
    [c copyFromTexture:color toTexture:copy];
    static id<MTLComputePipelineState> k;
    [c setComputePipelineState:kernel_of(dof_library(), @"dof_focus", &k)];
    [c setTexture:depth atIndex:0];
    [c setBuffer:focus offset:0 atIndex:0];
    [c setBytes:&a length:sizeof a atIndex:1];
    [c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [c endEncoding];
    static id<MTLRenderPipelineState> p;
    static MTLPixelFormat pf;
    if (!p || pf != color.pixelFormat) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [dof_library() newFunctionWithName:@"dof_vs"];
        pd.fragmentFunction = [dof_library() newFunctionWithName:@"dof_main"];
        pd.colorAttachments[0].pixelFormat = pf = color.pixelFormat;
        NSError *error = nil;
        p = [mtl newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!p) bl_fatal("depth of field pipeline: %s", error.localizedDescription.UTF8String);
    }
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, "dof");
    [e setRenderPipelineState:p];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, color.width, color.height, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, color.width, color.height}];
    [e setFragmentTexture:copy atIndex:0];
    [e setFragmentTexture:depth atIndex:1];
    [e setFragmentBuffer:focus offset:0 atIndex:0];
    [e setFragmentBytes:&a length:sizeof a atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    for (int i = 0; i < 4; i++)
        if (d.colorAttachments[i].texture) d.colorAttachments[i].loadAction = MTLLoadActionLoad;
    d.depthAttachment.loadAction = d.stencilAttachment.loadAction = MTLLoadActionLoad;
    enc = stat_render(d, "pass");
}

// --- motion blur ----------------------------------------------------------------------------
//
// BL_MBLUR (the Enhanced tab's "Motion Blur", default on): a camera's blur over its shutter,
// set by what moves. It reads the temporal scaler's motion vectors (taa_motion: the view's
// own from the depth, the characters' drawn over them), so it needs the scaler running. Each
// pixel's motion is split into the view's (the depth taken back through the last frame's
// camera, as taa_motion does) and its own (the rest: a character walking, an arm swinging).
// Its own is blurred in full; the view's only once it is fast (a quick turn), easing in
// from MBLUR_VIEW_FROM to MBLUR_VIEW_FULL of the picture's height, so walking and looking
// round stay sharp. Both are scaled to a shutter open MBLUR_SHUTTER seconds, whatever the
// frame rate, and kept under MBLUR_MOST of the height. As the published reconstruction
// filter does it: the largest motion over 16-pixel tiles and their neighbours, so a moving
// arm smears over the still wall beside it; then 12 taps along that motion, each counted
// where its own blur reaches the pixel when it lies in front, the pixel's when behind
// (mblur_vel, mblur_tile, mblur_near, mblur_main). Runs on the scaler's result, before the
// view model and HUD: blurred before it, the smear lay over still pixels whose motion said
// nothing moved there, so the scaler kept it in its history and moving things left a trail
// of copies behind them. The motion is worked out at the world view's size and the blur
// drawn at the scaler's (ratio).

#define MBLUR_SHUTTER (1.0f / 120)
#define MBLUR_MOST 0.03f
#define MBLUR_VIEW_FROM 0.015f
#define MBLUR_VIEW_FULL 0.05f
#define MBLUR_TILE 16

static float mblur_scale;  // this frame: the shutter over the time since the last

// Once per world view (post_run, after taa_motion): whether it is due, and the shutter's share.
static void mblur_step(void)
{
    static uint64_t last;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    float dt = last ? (float)(now - last) * 1e-9f : 1.0f / 60;
    last = now;
    dt = fminf(fmaxf(dt, 1.0f / 240), 1.0f / 20);
    mblur_scale = MBLUR_SHUTTER / dt;
    mblur_now = env_mblur && taa_pending;
}

struct mblur_params {
    float reproj[4][4];  // taa_motion's, as columns
    float size[2], offset[2];
    float alpha, beta, scale, most;
    float view_from, view_full, frame, tile;
    float out[2], ratio[2];  // the picture's size, and it over the world view's
};

static NSString *const mblur_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct MP { float4x4 reproj; float2 size, offset; float alpha, beta, scale, most, view_from, view_full, frame, tile;\n"
     "            float2 out, ratio; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V mblur_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     // The blur at a pixel, in pixels: its own motion in full, the view's once fast.
     "kernel void mblur_vel(depth2d<float> z [[texture(0)]], texture2d<float> mv [[texture(1)]],\n"
     "                      texture2d<float, access::write> out [[texture(2)]], constant MP &p [[buffer(0)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (any(float2(gid) >= p.size)) return;\n"
     "    float d = z.read(gid);\n"
     "    float2 ndc = float2((float(gid.x) + 0.5) / p.size.x * 2.0 - 1.0, 1.0 - (float(gid.y) + 0.5) / p.size.y * 2.0) - p.offset;\n"
     "    float4 q = p.reproj * float4(ndc, d, 1.0);\n"
     "    float2 view = (q.w > 1e-6 ? q.xy / q.w - ndc : float2(0.0)) * float2(0.5, -0.5) * p.size;\n"
     "    float2 mo = mv.read(gid).xy * p.size;\n"
     "    float2 own = mo - view;\n"
     "    if (dot(own, own) < 0.25) own = 0.0;\n"
     "    float vl = length(view) * p.scale;\n"
     "    float2 b = (own + view * smoothstep(p.view_from, p.view_full, vl)) * p.scale;\n"
     "    float l = length(b);\n"
     "    if (!isfinite(l)) b = 0.0;\n"
     "    else if (l > p.most) b *= p.most / l;\n"
     "    out.write(float4(b, 0.0, 0.0), gid); }\n"
     // The largest blur over each tile (every other pixel), then over each tile's neighbours.
     "kernel void mblur_tile(texture2d<float> vel [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],\n"
     "                       constant MP &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;\n"
     "    int t = int(p.tile); float2 best = 0.0; float bl = 0.0;\n"
     "    for (int y = 0; y < t; y += 2)\n"
     "        for (int x = 0; x < t; x += 2) {\n"
     "            uint2 q = min(gid * uint(t) + uint2(x, y), uint2(p.size) - 1);\n"
     "            float2 v = vel.read(q).xy; float l = dot(v, v);\n"
     "            if (l > bl) bl = l, best = v;\n"
     "        }\n"
     "    out.write(float4(best, 0.0, 0.0), gid); }\n"
     "kernel void mblur_near(texture2d<float> tiles [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    int2 m = int2(tiles.get_width(), tiles.get_height()) - 1;\n"
     "    if (gid.x > uint(m.x) || gid.y > uint(m.y)) return;\n"
     "    float2 best = 0.0; float bl = 0.0;\n"
     "    for (int y = -1; y <= 1; y++)\n"
     "        for (int x = -1; x <= 1; x++) {\n"
     "            float2 v = tiles.read(uint2(clamp(int2(gid) + int2(x, y), int2(0), m))).xy; float l = dot(v, v);\n"
     "            if (l > bl) bl = l, best = v;\n"
     "        }\n"
     "    out.write(float4(best, 0.0, 0.0), gid); }\n"
     "static float lin(constant MP &p, float z) { return p.beta / min(z - p.alpha, -1e-7); }\n"
     "fragment float4 mblur_main(V in [[stage_in]], texture2d<float> src [[texture(0)]], depth2d<float> z [[texture(1)]],\n"
     "                           texture2d<float> vel [[texture(2)]], texture2d<float> nearest [[texture(3)]],\n"
     "                           constant MP &p [[buffer(0)]]) {\n"
     "    constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "    uint2 ip = uint2(in.pos.xy), ir = uint2(min(in.pos.xy / p.ratio, p.size - 1.0));\n"
     "    float4 c0 = src.read(ip);\n"
     "    float2 vn = nearest.read(ir / uint(p.tile)).xy * p.ratio;\n"
     "    float ln = length(vn);\n"
     "    if (!(ln >= 0.5) || !isfinite(ln) || any(!isfinite(c0.rgb))) return c0;\n"
     "    float w0 = lin(p, z.read(ir));\n"
     "    float lc = length(vel.read(ir).xy * p.ratio);\n"
     "    float j = fract(52.9829189 * fract(dot(in.pos.xy + p.frame * 5.588238, float2(0.06711056, 0.00583715)))) - 0.5;\n"
     "    float3 sum = c0.rgb / max(lc, 1.0); float ws = 1.0 / max(lc, 1.0);\n"
     "    for (int i = 0; i < 12; i++) {\n"
     "        float t = ((float(i) + 0.5 + j) / 12.0 - 0.5) * ln;\n"
     "        float2 q = in.pos.xy + vn / ln * t;\n"
     "        uint2 iq = uint2(clamp(q / p.ratio, float2(0.0), p.size - 1.0));\n"
     "        float ws_ = lin(p, z.read(iq)), ls_ = length(vel.read(iq).xy * p.ratio);\n"
     "        float front = saturate((w0 - ws_) / (0.02 * w0 + 1.0)), back = 1.0 - front;\n"
     "        float at = abs(t);\n"
     "        float w = front * saturate(1.0 - at / max(0.5 * ls_, 0.5)) + back * saturate(1.0 - at / max(0.5 * lc, 0.5));\n"
     "        float3 c = src.sample(ls, q / p.out).rgb;\n"
     "        if (any(!isfinite(c)) || !(w > 0.0)) continue;\n"
     "        sum += c * w, ws += w;\n"
     "    }\n"
     "    return float4(sum / ws, c0.a); }\n";

static id<MTLLibrary> mblur_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:mblur_source options:nil error:&error];
        if (!lib) bl_fatal("motion blur shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// The blur's own textures (0 the picture's copy, 1 the blur per pixel, 2 the tiles', 3
// their neighbours'), kept while the size holds.
static id<MTLTexture> mblur_texture(int i, MTLPixelFormat pf, NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t[4];
    if (!t[i] || t[i].width != w || t[i].height != h || t[i].pixelFormat != pf) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (i ? MTLTextureUsageShaderWrite : 0);
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

// From taa_resolve, on the scaler's result `color` (the window's size when upscaling),
// with the world view's depth: the picture blurred along what moves.
static void mblur_run(id<MTLTexture> color, id<MTLTexture> depth)
{
    if (!taa_mv || taa_mv.width != depth.width || taa_mv.height != depth.height) return;
    NSUInteger w = depth.width, h = depth.height, tw = (w + MBLUR_TILE - 1) / MBLUR_TILE, th = (h + MBLUR_TILE - 1) / MBLUR_TILE;
    NSUInteger ow = color.width, oh = color.height;
    struct mblur_params a;
    memcpy(a.reproj, ssr_reproj.reproj, sizeof a.reproj);
    a.size[0] = (float)w, a.size[1] = (float)h;
    memcpy(a.offset, ssr_reproj.offset, sizeof a.offset);
    a.alpha = view_proj.alpha, a.beta = view_proj.beta, a.scale = mblur_scale, a.most = MBLUR_MOST * (float)h;
    a.view_from = MBLUR_VIEW_FROM * (float)h, a.view_full = MBLUR_VIEW_FULL * (float)h;
    a.frame = (float)(frames % 64), a.tile = MBLUR_TILE;
    a.out[0] = (float)ow, a.out[1] = (float)oh, a.ratio[0] = (float)ow / w, a.ratio[1] = (float)oh / h;
    id<MTLTexture> copy = mblur_texture(0, color.pixelFormat, ow, oh), vel = mblur_texture(1, MTLPixelFormatRG16Float, w, h);
    id<MTLTexture> tiles = mblur_texture(2, MTLPixelFormatRG16Float, tw, th), nearest = mblur_texture(3, MTLPixelFormatRG16Float, tw, th);
    BLCompute *c = stat_compute("mblur");
    [c copyFromTexture:color toTexture:copy];
    static id<MTLComputePipelineState> kv, kt, kn;
    [c setComputePipelineState:kernel_of(mblur_library(), @"mblur_vel", &kv)];
    [c setTexture:depth atIndex:0];
    [c setTexture:taa_mv atIndex:1];
    [c setTexture:vel atIndex:2];
    [c setBytes:&a length:sizeof a atIndex:0];
    [c dispatchAlongside:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c setComputePipelineState:kernel_of(mblur_library(), @"mblur_tile", &kt)];
    [c setTexture:vel atIndex:0];
    [c setTexture:tiles atIndex:1];
    [c setBytes:&a length:sizeof a atIndex:0];
    [c dispatchThreadgroups:MTLSizeMake((tw + 7) / 8, (th + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c setComputePipelineState:kernel_of(mblur_library(), @"mblur_near", &kn)];
    [c setTexture:tiles atIndex:0];
    [c setTexture:nearest atIndex:1];
    [c dispatchThreadgroups:MTLSizeMake((tw + 7) / 8, (th + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c endEncoding];
    static id<MTLRenderPipelineState> p;
    static MTLPixelFormat pf;
    if (!p || pf != color.pixelFormat) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [mblur_library() newFunctionWithName:@"mblur_vs"];
        pd.fragmentFunction = [mblur_library() newFunctionWithName:@"mblur_main"];
        pd.colorAttachments[0].pixelFormat = pf = color.pixelFormat;
        NSError *error = nil;
        p = [mtl newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!p) bl_fatal("motion blur pipeline: %s", error.localizedDescription.UTF8String);
    }
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, "mblur");
    [e setRenderPipelineState:p];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, ow, oh, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, ow, oh}];
    [e setFragmentTexture:copy atIndex:0];
    [e setFragmentTexture:depth atIndex:1];
    [e setFragmentTexture:vel atIndex:2];
    [e setFragmentTexture:nearest atIndex:3];
    [e setFragmentBytes:&a length:sizeof a atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// --- frame generation ------------------------------------------------------------------
// MetalFX's frame interpolator makes a picture between each two of the game's, from the
// world view's depth and motion (the TAA section's taa_z and taa_mv) and its pictures as
// the temporal scaler left them, before the view model and HUD (fg_note, from world_up).
// The whole frame is handed over too, as the interpolator's UI texture with the world
// under it (uiTextureComposited): it takes out what was drawn over the world and puts it
// back on the in-between picture unmoved. The game still runs at its cap (fps_max): the
// in-between picture is shown first and the game's half a frame later (fg_between, the
// present thread), so the screen shows twice as many pictures as the game makes, half a
// frame behind. Only on such a screen, with a world view this frame and the last, the camera
// not cut.
static id<MTL4FXFrameInterpolator> fg;
static id<MTLTexture> fg_world[2], fg_frame, fg_out;  // world pictures (fg_at this frame's), whole frame, in-between
static int fg_at;
static long fg_noted = -10, fg_noted_before = -10;  // the frames whose world fg_world holds
static int fg_noted_reset;
static float fg_jitter[2], fg_proj[4];

static int fg_make(NSUInteger w, NSUInteger h, NSUInteger ow, NSUInteger oh)
{
    if (fg && fg.inputWidth == w && fg.inputHeight == h && fg.outputWidth == ow && fg.outputHeight == oh) return 1;
    fx_retire(fg);
    fg = nil;
    fg_noted = fg_noted_before = -10;
    if (![MTLFXFrameInterpolatorDescriptor supportsMetal4FX:mtl]) {
        LOG_ONCE("[metal] frame generation: MetalFX has no frame interpolator for Metal 4 on this GPU\n");
        return 0;
    }
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = d.outputTextureFormat = d.uiTextureFormat = MTLPixelFormatRGBA16Float;
    d.depthTextureFormat = MTLPixelFormatDepth32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.inputWidth = w, d.inputHeight = h;
    d.outputWidth = ow, d.outputHeight = oh;
    static id<MTL4Compiler> compiler;
    if (!compiler) compiler = [mtl newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    fg = [d newFrameInterpolatorWithDevice:mtl compiler:compiler];
    if (!fg) {
        LOG_ONCE("[metal] frame generation: MetalFX made no frame interpolator for %lux%lu to %lux%lu\n",
                 (unsigned long)w, (unsigned long)h, (unsigned long)ow, (unsigned long)oh);
        return 0;
    }
    fg.fence = mtl4_fence();  // in order with the passes around it
    MTLTextureUsage usage[4] = {fg.colorTextureUsage, fg.colorTextureUsage, fg.uiTextureUsage, fg.outputTextureUsage};
    id<MTLTexture> __strong *t[4] = {&fg_world[0], &fg_world[1], &fg_frame, &fg_out};
    static NSString *const labels[4] = {@"FG world", @"FG world", @"FG frame", @"FG between"};
    for (int i = 0; i < 4; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                     width:ow height:oh mipmapped:NO];
        td.usage = usage[i] | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        *t[i] = [mtl newTextureWithDescriptor:td];
        (*t[i]).label = labels[i];
    }
    fprintf(stderr, "[metal] frame generation: MetalFX frame interpolator, %lux%lu to %lux%lu\n", (unsigned long)w,
            (unsigned long)h, (unsigned long)ow, (unsigned long)oh);
    return 1;
}

// From world_up, once the temporal scaler (or FSR 4) has put the world view into `world`
// (the back buffer's window-sized texture); `reset` when it started its history again.
static void fg_note(id<MTLTexture> world, int reset)
{
    if (env_framegen && fps_max <= 0) LOG_ONCE("[metal] frame generation: off, as it needs a frame cap (BL_FPS_MAX=0)\n");
    if (!env_framegen || fps_max <= 0 || !(layer || getenv("BL_DUMP_DIR"))) return;
    if (!fg_make(taa_mv.width, taa_mv.height, world.width, world.height)) return;
    fg_at ^= 1;
    uint32_t r[4] = {0, 0, (uint32_t)world.width, (uint32_t)world.height};
    stretch_draw(world, r, fg_world[fg_at], r, 0);
    fg_noted_before = fg_noted, fg_noted = (long)frames;
    fg_noted_reset = reset;
    fg_jitter[0] = taa_jitter_sign * taa_jitter[0], fg_jitter[1] = taa_jitter_sign * taa_jitter[1];
    fg_proj[0] = view_proj.alpha, fg_proj[1] = view_proj.beta, fg_proj[2] = view_proj.p00, fg_proj[3] = view_proj.p11;
}

// From pass(), for the pass that ends the world view (its effects drawn in): the picture
// through the temporal scaler, or upscaling with no camera to go by this frame, stretched
// up; with upscaling the depth too, and the pass reopened on the window-sized targets for
// the view model and HUD.
static void world_up(struct d3d_state *s, MTL4RenderPassDescriptor *d)
{
    [enc endEncoding];
    struct obj *color = s->render_target[0], *depth = s->depth_stencil;
    id<MTLTexture> from = target_texture(color), zfrom = depth ? target_texture(depth) : nil;
    world_low = 0;
    id<MTLTexture> to = target_texture(color);
    int reset = taa_reset;
    if (taa_pending && taa_resolve(from, to)) {
        fg_note(to, reset);
    } else if (from != to) {
        uint32_t fr[4] = {0, 0, (uint32_t)from.width, (uint32_t)from.height}, tr[4] = {0, 0, (uint32_t)to.width, (uint32_t)to.height};
        stretch_draw(from, fr, to, tr, 1);
    }
    taa_pending = 0;
    d.colorAttachments[0].texture = to;
    d.colorAttachments[0].loadAction = MTLLoadActionLoad;
    if (depth) {
        id<MTLTexture> zto = target_texture(depth);
        if (zto != zfrom) world_depth_up(zfrom, zto);
        d.depthAttachment.texture = zto;
        d.stencilAttachment.texture = zto;
    }
    d.depthAttachment.loadAction = d.stencilAttachment.loadAction = MTLLoadActionLoad;
    enc = stat_render(d, "pass");
}

// Before the renderer's own drawing over the HUD (the pause menu's backdrop, the HUD's
// images): the world view's effects run and drawn in, as the first draw of the HUD would
// (post_before_draw), so they do not take the HUD for part of the world (the health and blood
// vials, drawn by bl_hud before the game's own HUD, were lighting the street); and the world
// view brought up to the window's size first, if the game's drawing since it ended has not.
static void post_run(struct d3d_state *s);
static void world_end_now(struct d3d_state *s)
{
    if (s->render_target[0] != s->back_buffer) return;
    if (view_state == 1) {
        post_run(s);
        if (ao_result || post_result || taa_pending || world_low) pass(s), end_pass();
        return;
    }
    if (world_low && view_state == 2) pass(s), end_pass();
}

// From present: a world view drawn smaller that no pass on the back buffer brought up to
// the window's size (a frame that ended with its world view, or had none), stretched up.
static void world_finish(void)
{
    if (!world_low) return;
    end_pass();
    id<MTLTexture> from = world_bb ? target_texture(world_bb) : nil, zfrom = world_ds ? target_texture(world_ds) : nil;
    world_low = 0;
    if (from) {
        id<MTLTexture> to = target_texture(world_bb);
        uint32_t fr[4] = {0, 0, (uint32_t)from.width, (uint32_t)from.height}, tr[4] = {0, 0, (uint32_t)to.width, (uint32_t)to.height};
        stretch_draw(from, fr, to, tr, 1);
    }
    if (zfrom) world_depth_up(zfrom, target_texture(world_ds));
}

// From present: the next frame's offset; a frame the scaler did not see breaks the history.
void bl_audio_note_listener(const float pos[3], const float m[4][4]);  // traced_audio.c

static void taa_frame_end(void)
{
    fx_retire(nil);
    static float scale = 2;  // BL_TAA_JITTER: the span in pixels, negative flipped for MetalFX
    static int resolved;
    // Upscaling: the whole pixel, and more steps to the pattern (8 for each window pixel a
    // world view pixel covers), as MetalFX asks for, so the scaler has every part of each
    // window pixel to build it from.
    float r = 1;  // the world view's share of the back buffer's width
    if (world_bb) {
        id<MTLTexture> full = target_full(world_bb);
        NSUInteger w, h;
        world_size(full, &w, &h);
        r = (float)w / (float)full.width;
    }
    unsigned phases = r < 1 ? (unsigned)ceilf(8 / (r * r)) : 8;
    if (scale == 2) scale = getenv("BL_TAA_JITTER") ? (float)atof(getenv("BL_TAA_JITTER")) : 0;
    // FSR 3 at native (None, fsr3_native.inc) takes the whole pixel it is made for. MTSR at
    // native takes half, as MetalFX and FSR 4 do: a whole pixel's pattern settled softer.
    float span = scale ? fabsf(scale) : r < 1 || upscaler == UPSCALER_NONE ? 1.0f : 0.5f;
    taa_jitter_sign = scale < 0 ? -1 : 1;
    resolved += taa_done;
    if (frames % 100 == 0) {
        fprintf(stderr, "[metal] TAA: %d of the last 100 frames through the scaler\n", resolved);
        if (resolved) {
            uint32_t *bad = taa_bad ? taa_bad.contents : NULL;
            fprintf(stderr, "[metal] TAA: its input: %u pixels not finite; own motion %.1f draws a frame (%.1f moving objects)\n",
                    bad ? bad[0] : 0, (double)taa_own / resolved, (double)taa_own_rigid / resolved);
            if (bad) bad[0] = 0;
        }
        taa_own = taa_own_rigid = 0;
        resolved = 0;
    }
    // BL_TAA_DUMP=n: every nth frame through the scaler, its input, motion and result to
    // BL_DUMP_DIR as taa_<slot>_in.png, _mv.png (taa_mv_show) and _out.png (and with
    // Upscaler None FSR 3's reactive mask, _reactive.png), over the oldest
    // of 80 slots, so quitting just after something keeps the last of it.
    // BL_TAA_DUMP_FROM=f: none before frame f.
    static int dump_every = -1, dumped, since;
    static long dump_from;
    if (dump_every < 0) {
        dump_every = getenv("BL_TAA_DUMP") ? atoi(getenv("BL_TAA_DUMP")) : 0;
        dump_from = getenv("BL_TAA_DUMP_FROM") ? atol(getenv("BL_TAA_DUMP_FROM")) : 0;
    }
    if (dump_every > 0 && taa_done && (long)frames >= dump_from && ++since >= dump_every) {
        since = 0;
        int slot = dumped++ % 80;
        end_pass();  // the frame's open pass first: one encoder at a time
        static id<MTLTexture> mv;
        if (!mv || mv.width != taa_mv.width || mv.height != taa_mv.height) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:taa_mv.width
                                                                                        height:taa_mv.height
                                                                                     mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            mv = [mtl newTextureWithDescriptor:td];
        }
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        rp.colorAttachments[0].texture = mv;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        BLRender *e = stat_render(rp, __func__);
        [e setRenderPipelineState:taa_pipeline(4, mv.pixelFormat)];
        [e setFragmentTexture:taa_mv atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        const char *dir = getenv("BL_DUMP_DIR") ? getenv("BL_DUMP_DIR") : ".";
        id<MTLTexture> all[3] = {taa_in, mv, taa_out};
        static const char *const names[3] = {"in", "mv", "out"};
        for (int i = 0; i < 3; i++) {
            char path[1024];
            snprintf(path, sizeof path, "%s/taa_%02d_%s.png", dir, slot, names[i]);
            write_png(read_target(all[i]), all[i].width, all[i].height, path);
        }
        if (reactive_frame == frames || fsr3.react_on) {  // FSR 3's reactive mask (Upscaler None)
            char path[1024];
            snprintf(path, sizeof path, "%s/taa_%02d_reactive.png", dir, slot);
            id<MTLTexture> rt = fsr3.react_on ? fsr3.react : reactive_texture(taa_in);
            write_png(read_target(rt), rt.width, rt.height, path);
        }
        static const char *const fx_names[5] = {"ao", "contact", "shadow", "ssr", "bounce"};
        for (int i = 0; i < 5; i++)
            if (taa_fx[i]) {
                char path[1024];
                snprintf(path, sizeof path, "%s/taa_%02d_%s.png", dir, slot, fx_names[i]);
                write_png(read_target(taa_fx[i]), taa_fx[i].width, taa_fx[i].height, path);
            }
    }
    if (!taa_done) taa_have_prev = 0, taa_reset = 1;
    // The world camera for the next frame's note_projection (taa_world_cam), and for the
    // traced room echo (traced_audio.c) where the player hears from.
    int world_cam = taa_world_cam(view_cam_last);
    if (world_cam >= 0) view_cam_known = 1, bl_audio_note_listener(view_cam_last, taa_cams[world_cam].m);
    taa_done = 0, taa_pending = 0, taa_ncams = 0;
    taa_phase = taa_phase % phases + 1;
    taa_jitter[0] = span * (halton(taa_phase, 2) - 0.5f);
    taa_jitter[1] = span * (halton(taa_phase, 3) - 0.5f);
}

// --- bloom and eye adaptation ---------------------------------------------------------
//
// Both work on the world view's own colours (post_run's copy, before the HUD; the bloom
// with the light past white the back buffer holds, the eye within white):
// - Bloom (BL_BLOOM, bloom_run): what is brighter than BL_BLOOM_THRESHOLD (by luminance,
//   with a soft knee; each pixel weighted down by its brightness against single-pixel
//   flicker) is halved in size six times and spread back up, each level adding the next
//   one's blur (dual filtering), and post_apply adds BL_BLOOM_STRENGTH of it: lamps, neon
//   and lit windows glow into the dark around them.
// - Eye adaptation (BL_EXPOSURE, exposure_run): the view's brightness, the geometric mean
//   of 64x36 points weighted to the middle, against a typical Bloodlines scene (0.095 in
//   the game's colours, measured over many views): the exposure goes some of the way
//   towards evening it out (the 0.4th power, within BL_EXPOSURE_RANGE), over about a
//   second and a half, so a dark street lifts a little and a lit room dims. It stays on
//   the GPU (a buffer post_apply reads); "show" draws it as a bar at the top.
// post_apply scales the colour by the exposure, adds the glow, and rolls off what that
// pushes past white.
static id<MTLTexture> post_glow, post_bounce, post_glare;
#define BLOOM_LEVELS 6
#define EXPOSURE_REF 0.095f

static id<MTLTexture> bloom_texture(int i, NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t[2 * BLOOM_LEVELS + 1];
    MTLPixelFormat pf = i == 2 * BLOOM_LEVELS ? MTLPixelFormatR16Float : MTLPixelFormatRGBA16Float;
    if (!t[i] || t[i].width != w || t[i].height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

struct bloom_params {
    float src[2];             // the source's size in pixels
    float threshold, knee;    // bright pass
    float ref, power;         // exposure: the typical brightness, how far to even it out
    float lo, hi;             // and its range
    float rate;               // the share of the way to go this frame (0: jump there)
    float pad[3];
};

static NSString *const bloom_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct BP { float2 src; float threshold, knee, ref, power, lo, hi, rate; float3 pad; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V bloom_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     "constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }\n"
     // Half size: four bilinear reads (a 4x4 box), each the bright part of its colour,
     // weighted by 1 / (1 + luminance) so one bright pixel does not flicker as a blob.
     "fragment float4 bloom_bright(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant BP &b [[buffer(0)]]) {\n"
     "    float2 uv = in.pos.xy * 2.0 / b.src, d = 1.0 / b.src;\n"
     "    float3 sum = 0.0; float ws = 0.0;\n"
     "    for (int i = 0; i < 4; i++) {\n"
     "        float3 c = src.sample(ls, uv + d * float2(i & 1 ? 1.0 : -1.0, i & 2 ? 1.0 : -1.0)).rgb;\n"
     "        float l = luma(c), x = clamp(l - b.threshold + b.knee, 0.0, 2.0 * b.knee);\n"
     "        float k = max(x * x / (4.0 * b.knee + 1e-5), l - b.threshold) / max(l, 1e-4);\n"
     "        float w = 1.0 / (1.0 + l);\n"
     "        sum += c * max(k, 0.0) * w, ws += w;\n"
     "    }\n"
     "    return float4(sum / ws, 1.0); }\n"
     // Half size again: the centre and four diagonal reads (dual filtering's down step).
     "fragment float4 bloom_down(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant BP &b [[buffer(0)]]) {\n"
     "    float2 uv = in.pos.xy * 2.0 / b.src, d = 1.0 / b.src;\n"
     "    float3 c = src.sample(ls, uv).rgb * 4.0;\n"
     "    c += src.sample(ls, uv + float2(-d.x, -d.y)).rgb + src.sample(ls, uv + float2(d.x, -d.y)).rgb;\n"
     "    c += src.sample(ls, uv + float2(-d.x, d.y)).rgb + src.sample(ls, uv + float2(d.x, d.y)).rgb;\n"
     "    return float4(c / 8.0, 1.0); }\n"
     // Back up: this level plus the smaller one's blur (a tent of nine reads).
     "fragment float4 bloom_up(V in [[stage_in]], texture2d<float> here [[texture(0)]], texture2d<float> small [[texture(1)]],\n"
     "                         constant BP &b [[buffer(0)]]) {\n"
     "    float2 uv = in.pos.xy / b.src, d = 1.0 / b.src;\n"
     "    float3 c = small.sample(ls, uv).rgb * 4.0;\n"
     "    c += (small.sample(ls, uv + float2(-d.x, 0.0)).rgb + small.sample(ls, uv + float2(d.x, 0.0)).rgb +\n"
     "          small.sample(ls, uv + float2(0.0, -d.y)).rgb + small.sample(ls, uv + float2(0.0, d.y)).rgb) * 2.0;\n"
     "    c += small.sample(ls, uv - d).rgb + small.sample(ls, uv + d).rgb + small.sample(ls, uv + float2(d.x, -d.y)).rgb +\n"
     "         small.sample(ls, uv + float2(-d.x, d.y)).rgb;\n"
     "    return float4(here.read(uint2(in.pos.xy)).rgb + c / 16.0, 1.0); }\n"
     // 64x36 points of the view: the log of their luminance (four reads each).
     "fragment float bloom_lum(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant BP &b [[buffer(0)]]) {\n"
     "    float2 uv = in.pos.xy / float2(64.0, 36.0), d = 0.25 / float2(64.0, 36.0);\n"
     "    float l = 0.0;\n"
     // Within white, as the back buffer held it when the exposure was tuned.
     "    for (int i = 0; i < 4; i++) l += luma(min(src.sample(ls, uv + d * float2(i & 1 ? 1.0 : -1.0, i & 2 ? 1.0 : -1.0)).rgb, 1.0));\n"
     "    return log(max(l * 0.25, 1e-3)); }\n"
     // One group: the weighted mean, the exposure it asks for, and a step towards it.
     "kernel void bloom_adapt(texture2d<float> lt [[texture(0)]], device float *eye [[buffer(1)]],\n"
     "                        constant BP &b [[buffer(0)]], uint t [[thread_index_in_threadgroup]]) {\n"
     "    threadgroup float sl[256], sw[256];\n"
     "    float l = 0.0, w = 0.0;\n"
     "    for (uint i = t; i < 64 * 36; i += 256) {\n"
     "        float2 q = (float2(i % 64, i / 64) + 0.5) / float2(64.0, 36.0) * 2.0 - 1.0;\n"
     "        float k = clamp(1.0 - 0.5 * dot(q, q), 0.25, 1.0);\n"
     "        l += k * lt.read(uint2(i % 64, i / 64)).x, w += k;\n"
     "    }\n"
     "    sl[t] = l, sw[t] = w;\n"
     "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    for (uint s = 128; s > 0; s >>= 1) {\n"
     "        if (t < s) sl[t] += sl[t + s], sw[t] += sw[t + s];\n"
     "        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    }\n"
     "    if (t == 0) {\n"
     "        float mean = exp(sl[0] / sw[0]), want = clamp(pow(b.ref / mean, b.power), b.lo, b.hi);\n"
     "        eye[0] = b.rate <= 0.0 || !(eye[0] > 0.0) ? want : mix(eye[0], want, b.rate);\n"
     "        eye[1] = mean;\n"
     "    }\n"
     "}\n"
     "struct GP { float2 src, dir; float step, fade, threshold, pad; };\n"
     "fragment float4 glare_bright(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant GP &g [[buffer(0)]]) {\n"
     "    float2 uv = in.pos.xy * 4.0 / g.src, d = 1.0 / g.src;\n"
     "    float3 sum = 0.0;\n"
     "    for (int i = 0; i < 4; i++) {\n"
     "        float3 c = src.sample(ls, uv + d * float2(i & 1 ? 1.0 : -1.0, i & 2 ? 1.0 : -1.0)).rgb;\n"
     "        float l = luma(c);\n"
     "        sum += c * saturate((l - g.threshold) / max(l, 1e-4)) / (1.0 + 0.5 * l);\n"
     "    }\n"
     "    return float4(sum * 0.25, 1.0); }\n"
     "fragment float4 glare_streak(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant GP &g [[buffer(0)]]) {\n"
     "    float2 uv = in.pos.xy / g.src, d = g.dir * g.step / g.src;\n"
     "    float3 sum = 0.0; float ws = 0.0;\n"
     "    for (int i = -3; i <= 3; i++) {\n"
     "        float w = pow(g.fade, abs(float(i)) * g.step);\n"
     "        sum += src.sample(ls, uv + d * float(i)).rgb * w, ws += w;\n"
     "    }\n"
     "    return float4(sum / ws, 1.0); }\n"
     "fragment float4 glare_mix(V in [[stage_in]], texture2d<float> h [[texture(0)]], texture2d<float> v [[texture(1)]],\n"
     "                          constant GP &g [[buffer(0)]]) {\n"
     "    uint2 q = uint2(in.pos.xy);\n"
     "    return float4(h.read(q).rgb + 0.5 * v.read(q).rgb, 1.0); }\n";

static id<MTLLibrary> bloom_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:bloom_source options:nil error:&error];
        if (!lib) bl_fatal("bloom shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// 0 bright, 1 down, 2 up (RGBA16Float), 3 luminance (R16Float).
static id<MTLRenderPipelineState> bloom_pipeline(int kind)
{
    static id<MTLRenderPipelineState> p[4];
    if (p[kind]) return p[kind];
    static NSString *const names[] = {@"bloom_bright", @"bloom_down", @"bloom_up", @"bloom_lum"};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [bloom_library() newFunctionWithName:@"bloom_vs"];
    d.fragmentFunction = [bloom_library() newFunctionWithName:names[kind]];
    d.colorAttachments[0].pixelFormat = kind == 3 ? MTLPixelFormatR16Float : MTLPixelFormatRGBA16Float;
    NSError *error = nil;
    p[kind] = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p[kind]) bl_fatal("bloom pipeline: %s", error.localizedDescription.UTF8String);
    return p[kind];
}

static void bloom_pass(int kind, id<MTLTexture> target, id<MTLTexture> t0, id<MTLTexture> t1, const struct bloom_params *b)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:bloom_pipeline(kind)];
    [e setFragmentTexture:t0 atIndex:0];
    [e setFragmentTexture:t1 atIndex:1];
    [e setFragmentBytes:b length:sizeof *b atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static struct bloom_params bloom_base(void)
{
    struct bloom_params b = {{0, 0}, env_bloom_threshold, 0.2f, EXPOSURE_REF, 0.4f, env_exposure_lo, env_exposure_hi, 0};
    return b;
}

// The glow at half size (post_apply adds it).
static id<MTLTexture> bloom_run(id<MTLTexture> color)
{
    struct bloom_params b = bloom_base();
    id<MTLTexture> down[BLOOM_LEVELS], src = color;
    NSUInteger w = color.width, h = color.height;
    for (int i = 0; i < BLOOM_LEVELS; i++) {
        w = (w + 1) / 2, h = (h + 1) / 2;
        down[i] = bloom_texture(i, w ? w : 1, h ? h : 1);
        b.src[0] = (float)src.width, b.src[1] = (float)src.height;
        bloom_pass(i ? 1 : 0, down[i], src, nil, &b);
        src = down[i];
    }
    id<MTLTexture> up = down[BLOOM_LEVELS - 1];
    for (int i = BLOOM_LEVELS - 2; i >= 0; i--) {
        id<MTLTexture> out = bloom_texture(BLOOM_LEVELS + i, down[i].width, down[i].height);
        b.src[0] = (float)down[i].width, b.src[1] = (float)down[i].height;
        bloom_pass(2, out, down[i], up, &b);
        up = out;
    }
    return up;
}

// The lamps' glare (BL_GLARE, the Enhanced tab's "Lens Glare", default on), as a camera's
// lens streaks a bright light at night: what is past BL_GLARE_THRESHOLD (1, white), at a
// quarter size, streaked a long way sideways (four steps of seven reads, 1, 3, 9 and 27
// apart, fading over about 30 pixels) and a little up and down (two steps, 1 and 3, over
// about 8), and post_apply adds BL_GLARE_STRENGTH (0.8) of it after the bloom. Each step's
// reads are no further apart than the last step's streak is wide, so the streak is smooth:
// with steps of 4 and 16 it came out as copies of a long bright thing (a wet traffic
// light's arm) a step apart.
struct glare_params {
    float src[2], dir[2];       // the source's size in pixels; the streak's way
    float step, fade;           // the reads' spacing; the weight's fall a pixel
    float threshold, pad;
};

static id<MTLTexture> glare_texture(int i, NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t[5];
    if (!t[i] || t[i].width != w || t[i].height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

static void glare_pass(NSString *name, id<MTLTexture> target, id<MTLTexture> t0, id<MTLTexture> t1,
                       const struct glare_params *g)
{
    static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    id<MTLRenderPipelineState> p = cache[name];
    if (!p) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [bloom_library() newFunctionWithName:@"bloom_vs"];
        d.fragmentFunction = [bloom_library() newFunctionWithName:name];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        NSError *error = nil;
        p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
        if (!p) bl_fatal("glare pipeline: %s", error.localizedDescription.UTF8String);
        cache[name] = p;
    }
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, "glare");
    [e setRenderPipelineState:p];
    [e setFragmentTexture:t0 atIndex:0];
    [e setFragmentTexture:t1 atIndex:1];
    [e setFragmentBytes:g length:sizeof *g atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// The glare at a quarter size (post_apply adds it).
static id<MTLTexture> glare_run(id<MTLTexture> color)
{
    NSUInteger w = (color.width + 3) / 4, h = (color.height + 3) / 4;
    id<MTLTexture> bright = glare_texture(0, w, h), a = glare_texture(1, w, h), b = glare_texture(2, w, h);
    id<MTLTexture> v = glare_texture(3, w, h), out = glare_texture(4, w, h);
    struct glare_params g = {{(float)color.width, (float)color.height}, {0, 0}, 1, 1, env_glare_threshold, 0};
    glare_pass(@"glare_bright", bright, color, nil, &g);
    g.src[0] = (float)w, g.src[1] = (float)h;
    g.dir[0] = 1, g.dir[1] = 0, g.fade = expf(-1 / 30.0f);
    g.step = 1, glare_pass(@"glare_streak", a, bright, nil, &g);
    g.step = 3, glare_pass(@"glare_streak", b, a, nil, &g);
    g.step = 9, glare_pass(@"glare_streak", a, b, nil, &g);
    g.step = 27, glare_pass(@"glare_streak", b, a, nil, &g);
    g.dir[0] = 0, g.dir[1] = 1, g.fade = expf(-1 / 8.0f);
    g.step = 1, glare_pass(@"glare_streak", a, bright, nil, &g);
    g.step = 3, glare_pass(@"glare_streak", v, a, nil, &g);
    glare_pass(@"glare_mix", out, b, v, &g);
    return out;
}

static id<MTLBuffer> exposure_buffer(void)
{
    static id<MTLBuffer> buf;
    if (!buf) {
        buf = [mtl newBufferWithLength:16 options:MTLResourceStorageModeShared];
        float one[4] = {1, EXPOSURE_REF, 0, 0};
        memcpy(buf.contents, one, sizeof one);
    }
    return buf;
}

// The eye's exposure for this frame, into exposure_buffer.
static void exposure_run(id<MTLTexture> color)
{
    static id<MTLComputePipelineState> adapt;
    static double last;
    if (!adapt) {
        NSError *error = nil;
        adapt = [mtl newComputePipelineStateWithFunction:[bloom_library() newFunctionWithName:@"bloom_adapt"]
                                                   error:&error];
        if (!adapt) bl_fatal("eye adaptation: %s", error.localizedDescription.UTF8String);
    }
    struct bloom_params b = bloom_base();
    double now = CFAbsoluteTimeGetCurrent(), dt = last ? now - last : 0;
    last = now;
    // About 1.5 s to adapt (63% in 0.5 s); a long gap (a load, a menu) jumps there.
    b.rate = dt > 0.5 ? 0 : (float)(1 - exp(-dt / 0.5));
    id<MTLTexture> lum = bloom_texture(2 * BLOOM_LEVELS, 64, 36);
    bloom_pass(3, lum, color, nil, &b);
    BLCompute *e = stat_compute(__func__);
    [e setComputePipelineState:adapt];
    [e setTexture:lum atIndex:0];
    [e setBytes:&b length:sizeof b atIndex:0];
    [e setBuffer:exposure_buffer() offset:0 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    [e endEncoding];
}

// --- bounced light ----------------------------------------------------------------------
//
// Screen-space indirect lighting (BL_SSIL, ssil_picture and ssil_run): light bounced off what is on screen
// onto what is near it, so the bar's green neon tints the floor and stools and a club's red
// lights the walls and people around them. The map's lightmaps already hold the light
// bounced between walls and floors; this adds what they cannot: bright things on screen and
// the characters and props among them. Its filters come from Godot 4.4's SSIL (Intel's
// ASSAO turned into indirect light by Godot's renderer team), MIT licensed:
//
//   Copyright (c) 2016, Intel Corporation
//   Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md).
//   Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this
//   software and associated documentation files (the "Software"), to deal in the Software
//   without restriction, including without limitation the rights to use, copy, modify,
//   merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
//   permit persons to whom the Software is furnished to do so, subject to the following
//   conditions: The above copyright notice and this permission notice shall be included in
//   all copies or substantial portions of the Software. THE SOFTWARE IS PROVIDED "AS IS",
//   WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
//   WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
//   NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR
//   OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT
//   OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
//
// The light is gathered with the ambient occlusion (ao_main_il), along its slices'
// steps and 10 more a side out to BL_SSIL_RADIUS or the screen's edge, spaced out
// exponentially (dense near, sparse far): each step's light counts for the
// sectors of the slice it is the first to cover (Therrien, Levesque and Gilet 2023's
// indirect light from the same visibility bitmasks), so what is nearer hides what is
// behind it and the depth is walked once for both. What stays from Godot's: the depth
// edges and its smart blur. Everything on screen gives back its light, the map's own
// surfaces too, as ReShade's RTGI has it (the lightmaps' own bounced light is counted
// again: BL_SSIL_STRENGTH sets how much shows). A step's thickness (how far behind a
// surface it hides what lies there) grows with its distance. The light it reads is this
// frame's world view made into a source (ssil_vol0, ssil_vol): a quarter-resolution
// copy in five levels, each blurred only over its own surface (taps weighted by how near
// they lie to its plane), with the surfaces' facing beside it, so a step reads a level
// that grows with its length, blurred without bleeding across edges, and a wall facing
// away gives nothing. Each surface's own colour comes from the game's
// shaders, which also write it (albedo_texture, d3d_shader_variant albedo), and post_apply
// multiplies by that. Last frame's bounced light is added into the colour it reads, on
// the surfaces' colour as post_apply adds it, so light bounces on again from what it lit
// and reaches round corners; each bounce keeps at most 80% of it, so it stays bounded.
// The half-resolution result is brought to full resolution guided by the depth buffer, so it
// does not leak across the outlines of things in front. BL_SSIL=1 turns it on (the
// options' check box), BL_SSIL=show shows the bounced light alone and BL_SSIL=albedo the
// surfaces' colour; BL_SSIL_RADIUS (world units, default 2000), BL_SSIL_STRENGTH (default
// 3), BL_SSIL_BLUR (filter passes, default 5). Under TAA the occlusion's pattern turns each
// frame and the result is added up over up to 32 frames (ssil_history), with how much its
// brightness varies from frame to frame. The filter after (ssil_filter) is an edge-avoiding
// a-trous wavelet guided by that variance (Schied et al. 2017, "Spatiotemporal
// Variance-Guided Filtering"): 5x5 taps 1, 2, 4, 8 and 16 pixels apart, each weighted by how
// well its depth fits this pixel's surface and how close its brightness is, measured in
// the noise that is left. A settled pixel has little noise left and keeps its detail; one
// just uncovered, with few frames behind it, is noisy and is spread wide.

struct ssil_params {
    float hsize[2], px[2];         // half-resolution size, and one pixel of it in uv
    float edge_sharpness;          // the blur's: 0 stops at every depth edge
    float feedback;                // last frame's bounced light added into the colour this much
    float alpha, beta;             // the depth buffer to view depth: beta / (d - alpha)
    float full[2];                 // full-resolution size
    float use_mv, pad;             // 1: last frame's reprojected (TAA's motion vectors); -1: the
                                   // history starts again (ssil_history)
    float step;                    // ssil_filter: its taps' spacing in pixels; ssil_vol: the level it makes
    float first;                   // ssil_filter: 0 a later pass, 1 the first on this frame's
                                   // alone, 2 the first on the history (alpha: its frames)
    float p00, p11;                // projection scales in x and y
};

static NSString *const ssil_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct SLP { float2 hsize, px; float edge_sharpness, feedback, alpha, beta; float2 full; float use_mv, pad;\n"
     "             float step, first, p00, p11; };\n"
     "constant float SSIL_FRAMES = 32.0;\n"
     "static float luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }\n"
     // The gather leaves a few pixels not finite (at the picture's corners); taken as no
     // light, so the filter's wide taps do not spread them into black squares.
     "static float4 finite_or_0(float4 v) { return all(isfinite(v)) ? v : float4(0.0); }\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V ssil_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     // The world view at half resolution (mipmapped afterwards), what the light bounces off,
     // with last frame's bounced light (prev, moved along the camera's motion under TAA) on
     // the surfaces' colour (alb) as post_apply adds it, so it bounces on.
     "fragment float4 ssil_color(V in [[stage_in]], texture2d<float> c [[texture(0)]], texture2d<float> prev [[texture(1)]],\n"
     "                           texture2d<float> mv [[texture(2)]], texture2d<float> alb [[texture(3)]],\n"
     "                           constant SLP &a [[buffer(0)]]) {\n"
     "    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "    float2 uv = in.pos.xy * a.px;\n"
     // Within white, as the back buffer held it when this was tuned.
     "    float3 col = min(c.sample(s, uv).rgb, 1.0);\n"
     // What this bounced light added last frame goes on, as it lit each surface.
     "    if (a.feedback > 0.0) {\n"
     "        float2 q = uv;\n"
     "        if (a.use_mv > 0.0) q += mv.read(uint2(min(int2(in.pos.xy) * 2, int2(mv.get_width(), mv.get_height()) - 1))).xy;\n"
     "        float3 b = prev.sample(s, q).rgb;\n"
     // Each bounce keeps at most 80% (the surfaces' colour capped), so the light added
     // on frame by frame stays bounded.
     "        if (all(q >= 0.0) && all(q <= 1.0) && all(isfinite(b))) col += a.feedback * b * min(alb.sample(s, uv).rgb, 0.8);\n"
     "    }\n"
     "    return float4(col, 1.0); }\n"
     // The bounced light's source (ssil_volume), at a quarter of the full resolution, in
     // SSIL_LEVELS levels. Level 0: each 2x2 of that picture, each pixel weighted by how near
     // it lies to the plane of the nearest of them (and that one to its own plane), the sky
     // left out; beside it (dir) their facing from the depth, times their brightness, and
     // the brightness; and (geo) the nearest one's facing and view depth, for the levels
     // after. Level k: level k - 1's 3x3 taps 2^(k-1) texels apart, weighted the same way by
     // the plane through this one. So the light far samples read is blurred over its own
     // surface, not across the edges of things in front.
     "static float3 hpos(constant SLP &a, float2 c, float w) {\n"  // c: half-resolution pixels
     "    float2 ndc = float2(c.x * 2.0 / a.hsize.x - 1.0, 1.0 - c.y * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     "static float3 hat(constant SLP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    return hpos(a, float2(p) + 0.5, w <= 0.0 ? 1e6 : w); }\n"
     "static float3 hnormal(constant SLP &a, texture2d<float> zt, int2 p, float3 P) {\n"
     "    float3 l = hat(a, zt, p - int2(1, 0)), r = hat(a, zt, p + int2(1, 0));\n"
     "    float3 u = hat(a, zt, p - int2(0, 1)), b = hat(a, zt, p + int2(0, 1));\n"
     "    float3 dx = abs(r.z - P.z) < abs(P.z - l.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < abs(P.z - u.z) ? b - P : P - u;\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    return dot(N, P) > 0.0 ? -N : N; }\n"
     "static float plane_w(float3 P, float3 N, float3 P0, float3 N0, float z0) {\n"
     "    float pd = max(abs(dot(P - P0, N0)), abs(dot(P - P0, N))) / z0 * 16.0;\n"
     "    return exp(-pd * pd); }\n"
     "kernel void ssil_vol0(texture2d<float> pic [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                      texture3d<float, access::read_write> rad [[texture(2)]],\n"
     "                      texture3d<float, access::read_write> dir [[texture(3)]],\n"
     "                      texture2d<float, access::write> geo [[texture(4)]], constant SLP &a [[buffer(0)]],\n"
     "                      uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= rad.get_width() || g.y >= rad.get_height()) return;\n"
     "    int2 hs = int2(a.hsize) - 1, b = int2(g) * 2, c = b;\n"
     "    float zc = 1e30;\n"
     "    for (int k = 0; k < 4; k++) {\n"
     "        int2 q = min(b + int2(k & 1, k >> 1), hs);\n"
     "        float z = zt.read(uint2(q)).x;\n"
     "        if (z > 0.0 && z < zc) zc = z, c = q;\n"
     "    }\n"
     "    if (zc > 1e29) { rad.write(0.0, uint3(g, 0)), dir.write(0.0, uint3(g, 0)), geo.write(0.0, g); return; }\n"
     "    float3 P0 = hat(a, zt, c), N0 = hnormal(a, zt, c, P0), sum = 0.0;\n"
     "    float4 ds = 0.0;\n"
     "    float ws = 0.0;\n"
     "    for (int k = 0; k < 4; k++) {\n"
     "        int2 q = min(b + int2(k & 1, k >> 1), hs);\n"
     "        if (zt.read(uint2(q)).x <= 0.0) continue;\n"
     "        float3 P = hat(a, zt, q), N = hnormal(a, zt, q, P), col = pic.read(uint2(q)).rgb;\n"
     "        float w = plane_w(P, N, P0, N0, zc), y = luma(col);\n"
     "        sum += col * w, ds += float4(N * y, y) * w, ws += w;\n"
     "    }\n"
     "    rad.write(float4(sum / ws, 1.0), uint3(g, 0)), dir.write(ds / ws, uint3(g, 0)), geo.write(float4(N0, zc), g); }\n"
     "kernel void ssil_vol(texture3d<float, access::read_write> rad [[texture(2)]],\n"
     "                     texture3d<float, access::read_write> dir [[texture(3)]],\n"
     "                     texture2d<float> geo [[texture(4)]], constant SLP &a [[buffer(0)]],\n"
     "                     uint2 g [[thread_position_in_grid]]) {\n"
     "    int2 vs = int2(rad.get_width(), rad.get_height());\n"
     "    if (int(g.x) >= vs.x || int(g.y) >= vs.y) return;\n"
     "    uint k = uint(a.step);\n"
     "    float4 g0 = geo.read(g);\n"
     "    if (g0.w <= 0.0) { rad.write(0.0, uint3(g, k)), dir.write(0.0, uint3(g, k)); return; }\n"
     "    float3 P0 = hpos(a, float2(g) * 2.0 + 1.0, g0.w);\n"
     "    float4 sum = 0.0, ds = 0.0;\n"
     "    float ws = 0.0;\n"
     "    int dil = 1 << (k - 1u);\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            int2 q = int2(g) + int2(i, j) * dil;\n"
     "            if (any(q < 0) || any(q >= vs)) continue;\n"
     "            float4 gq = geo.read(uint2(q));\n"
     "            if (gq.w <= 0.0) continue;\n"
     "            float w = plane_w(hpos(a, float2(q) * 2.0 + 1.0, gq.w), gq.xyz, P0, g0.xyz, g0.w);\n"
     "            sum += rad.read(uint3(uint2(q), k - 1u)) * w, ds += dir.read(uint3(uint2(q), k - 1u)) * w, ws += w;\n"
     "        }\n"
     "    rad.write(ws > 0.0 ? sum / ws : 0.0, uint3(g, k)), dir.write(ws > 0.0 ? ds / ws : 0.0, uint3(g, k)); }\n"
     // The filter (one pass): 5x5 taps a.step pixels apart (the B3 spline's 1/16, 1/4, 3/8),
     // each weighted by how far its view depth is from the plane through this pixel (the
     // smaller-sided depth slopes, so a floor seen edge-on still counts) and by how far its
     // brightness is from this pixel's, in 4 of the noise's standard deviations. The noise is
     // the variance in alpha, carried from pass to pass with the squared weights; the first
     // pass makes it: on the history, the brightness's variance over its frames divided by
     // that many (what is left of it in their mean), at least the 3x3 one around while it
     // has few; on this frame's alone, the 3x3 one.
     "fragment float4 ssil_filter(V in [[stage_in]], texture2d<float> src [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                            texture2d<float> mom [[texture(2)]], constant SLP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy), hs = int2(a.hsize) - 1;\n"
     "    float4 c = finite_or_0(src.read(uint2(p)));\n"
     "    float z = zt.read(uint2(p)).x;\n"
     "    if (z <= 0.0) return float4(c.rgb, 0.0);\n"
     "    float var = c.a;\n"
     "    if (a.first > 0.0) {\n"
     "        float s1 = 0.0, s2 = 0.0;\n"
     "        for (int j = -1; j <= 1; j++)\n"
     "            for (int i = -1; i <= 1; i++) {\n"
     "                float l = luma(finite_or_0(src.read(uint2(clamp(p + int2(i, j), int2(0), hs)))).rgb);\n"
     "                s1 += l, s2 += l * l;\n"
     "            }\n"
     "        float sv = max(s2 / 9.0 - s1 * s1 / 81.0, 0.0);\n"
     "        if (a.first > 1.5) {\n"
     "            float n = max(c.a, 1.0);\n"
     "            float2 m = mom.read(uint2(p)).xy;\n"
     "            var = max(m.y - m.x * m.x, 0.0) / n;\n"
     "            if (n < 4.0) var = max(var, sv);\n"
     "        } else\n"
     "            var = sv;\n"
     "    }\n"
     "    float zl = zt.read(uint2(clamp(p - int2(1, 0), int2(0), hs))).x, zr = zt.read(uint2(clamp(p + int2(1, 0), int2(0), hs))).x;\n"
     "    float zd = zt.read(uint2(clamp(p - int2(0, 1), int2(0), hs))).x, zu = zt.read(uint2(clamp(p + int2(0, 1), int2(0), hs))).x;\n"
     "    float gx = abs(zr - z) < abs(z - zl) ? zr - z : z - zl, gy = abs(zu - z) < abs(z - zd) ? zu - z : z - zd;\n"
     "    float l0 = luma(c.rgb), sl = 4.0 * sqrt(var) + 1e-3, tol = 0.02 * z + 1.0;\n"
     "    const float k[3] = {0.375, 0.25, 0.0625};\n"
     "    float3 sum = 0.0;\n"
     "    float ws = 0.0, vs = 0.0;\n"
     "    for (int j = -2; j <= 2; j++)\n"
     "        for (int i = -2; i <= 2; i++) {\n"
     "            int2 o = int2(i, j) * int(a.step), q = p + o;\n"
     "            if (any(q < 0) || any(q > hs)) continue;\n"
     "            float zq = zt.read(uint2(q)).x;\n"
     "            if (zq <= 0.0) continue;\n"
     "            float4 v = finite_or_0(src.read(uint2(q)));\n"
     "            float w = k[abs(i)] * k[abs(j)];\n"
     "            if (i != 0 || j != 0) {\n"
     "                float dz = abs(zq - (z + gx * float(o.x) + gy * float(o.y)));\n"
     "                w *= exp(-dz / tol - abs(luma(v.rgb) - l0) / sl);\n"
     "            }\n"
     "            float vq = a.first > 0.0 ? var : v.a;\n"
     "            sum += v.rgb * w, vs += vq * w * w, ws += w;\n"
     "        }\n"
     "    return float4(sum / ws, vs / (ws * ws)); }\n"
     // Under TAA: added up over frames, before the filter. Each pixel keeps how many frames
     // it holds (alpha, up to SSIL_FRAMES) and takes this frame's as 1 / that, so a still
     // view settles on the mean of the turning pattern's many directions; beside it (the
     // second target) the mean of its brightness and of its square, for the filter's
     // noise. Last frame's is followed back along the camera's motion vectors (mv, full
     // resolution, texture coordinates, taa_motion) and dropped where the view depth there
     // then (zp) differs from this pixel's (zt): something moved in or out from behind. It
     // is kept within 2 standard deviations of the 3x3 neighbourhood's mean (wide, as this
     // frame's alone is noisy: a min/max range of noise pulls it about and makes it boil),
     // and only where that cuts it back by much (the light itself changed) does it start
     // again from a few frames.
     "struct HO { float4 c [[color(0)]]; float2 m [[color(1)]]; };\n"
     "fragment HO ssil_history(V in [[stage_in]], texture2d<float> cur [[texture(0)]],\n"
     "                         texture2d<float> hist [[texture(1)]], texture2d<float> mv [[texture(2)]],\n"
     "                         texture2d<float> zt [[texture(3)]], texture2d<float> zp [[texture(4)]],\n"
     "                         texture2d<float> mprev [[texture(5)]], constant SLP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy), hs = int2(a.hsize) - 1;\n"
     "    float4 c = finite_or_0(cur.read(uint2(p)));\n"
     "    float l = luma(c.rgb);\n"
     "    HO o = {float4(c.rgb, 1.0), float2(l, l * l)};\n"
     "    float3 s1 = 0.0, s2 = 0.0;\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            float3 v = finite_or_0(cur.read(uint2(clamp(p + int2(i, j), int2(0), hs)))).rgb;\n"
     "            s1 += v, s2 += v * v;\n"
     "        }\n"
     "    float3 mu = s1 / 9.0, sd = sqrt(max(s2 / 9.0 - mu * mu, 0.0)) * 2.0 + 0.01;\n"
     "    float z = zt.read(uint2(p)).x;\n"
     "    float2 m = mv.read(uint2(min(p * 2, int2(mv.get_width(), mv.get_height()) - 1))).xy;\n"
     "    float2 q = (in.pos.xy * a.px + m) * a.hsize;\n"
     "    if (a.use_mv < 0.0 || z <= 0.0 || any(q < 0.0) || any(q >= a.hsize)) return o;\n"
     "    float zh = zp.read(uint2(clamp(int2(q), int2(0), hs))).x;\n"
     "    if (zh <= 0.0 || abs(zh - z) > max(0.15 * z, 8.0)) return o;\n"
     "    constexpr sampler hs_(filter::linear, address::clamp_to_edge);\n"
     "    float4 h = hist.sample(hs_, q * a.px);\n"
     "    float2 hm = mprev.sample(hs_, q * a.px).xy;\n"
     "    if (!all(isfinite(h)) || !all(isfinite(hm))) return o;\n"
     "    float3 hc = clamp(h.rgb, mu - sd, mu + sd);\n"
     "    float n = min(max(h.a, 1.0) + 1.0, SSIL_FRAMES);\n"
     "    if (length(h.rgb - hc) > 0.05 + 0.5 * luma(hc)) n = min(n, 4.0);\n"
     "    o.c = float4(mix(hc, c.rgb, 1.0 / n), n);\n"
     "    o.m = mix(hm, o.m, 1.0 / n);\n"
     "    return o; }\n"
     // To full resolution: the four half-resolution pixels around, each weighted by how
     // close its depth is to this pixel's (dt, the depth buffer), so the light of a wall
     // behind does not spill onto the edge of a character in front; where none is close,
     // the closest one.
     "fragment float4 ssil_upscale(V in [[stage_in]], texture2d<float> src [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                             depth2d<float> dt [[texture(2)]], constant SLP &a [[buffer(0)]]) {\n"
     "    int2 p = int2(in.pos.xy);\n"
     "    float d = dt.read(uint2(p));\n"
     "    if (d >= 0.99999 || d <= 0.0) return 0.0;\n"
     "    float w = a.beta / (d - a.alpha);\n"
     "    float2 h = float2(p) * 0.5, t = fract(h);\n"  // half pixel q holds the depth of full pixel 2q
     "    int2 b = int2(floor(h)), hs = int2(a.hsize) - 1;\n"
     "    float4 sum = 0.0, nearest = 0.0;\n"
     "    float ws = 0.0, best = 1e30;\n"
     "    for (int j = 0; j < 2; j++)\n"
     "        for (int i = 0; i < 2; i++) {\n"
     "            uint2 q = uint2(clamp(b + int2(i, j), int2(0), hs));\n"
     "            float zq = zt.read(q).x;\n"
     "            float dz = abs((zq <= 0.0 ? 1e6 : zq) - w) / w;\n"
     "            float4 v = src.read(q);\n"
     "            float wt = ((i ? t.x : 1.0 - t.x) * (j ? t.y : 1.0 - t.y) + 1e-3) * exp(-dz * 20.0);\n"
     "            sum += v * wt, ws += wt;\n"
     "            if (dz < best) best = dz, nearest = v;\n"
     "        }\n"
     "    return ws > 1e-4 ? sum / ws : nearest; }\n";

// kind 0: colour copy; 1: filter; 2: the blend with last frame's; 3: to full resolution.
// (The bounced light itself is gathered with the occlusion, ao_main_il.)
static id<MTLLibrary> ssil_library;
static id<MTLRenderPipelineState> ssil_pipeline(int kind)
{
    static id<MTLRenderPipelineState> cache[4];
#define lib ssil_library
    if (cache[kind]) return cache[kind];
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:ssil_source options:nil error:&error];
        if (!lib) bl_fatal("bounced light shader: %s", error.localizedDescription.UTF8String);
    }
    static NSString *const names[] = {@"ssil_color", @"ssil_filter", @"ssil_history", @"ssil_upscale"};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"ssil_vs"];
    d.fragmentFunction = [lib newFunctionWithName:names[kind]];
    // The colour copy small (the occlusion's steps read it up to 54 times a pixel).
    d.colorAttachments[0].pixelFormat = kind == 0 ? MTLPixelFormatRG11B10Float : MTLPixelFormatRGBA16Float;
    if (kind == 2) d.colorAttachments[1].pixelFormat = MTLPixelFormatRG32Float;  // the brightness's moments
    NSError *error = nil;
    id<MTLRenderPipelineState> p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
    if (!p) bl_fatal("bounced light pipeline: %s", error.localizedDescription.UTF8String);
#undef lib
    return cache[kind] = p;
}

static id<MTLTexture> ssil_texture(int i, MTLPixelFormat pf, NSUInteger w, NSUInteger h, int mipmapped)
{
    static id<MTLTexture> t[11];
    if (!t[i] || t[i].width != w || t[i].height != h || t[i].pixelFormat != pf) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h
                                                                                 mipmapped:mipmapped != 0];
        // The occlusion's kernel writes 2 and 4 (ao_occlusion).
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (i == 2 || i == 4 ? MTLTextureUsageShaderWrite : 0);
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

// `target2`: the history's second target (its brightness's moments).
static void ssil_pass(int kind, id<MTLTexture> target, id<MTLTexture> target2, id<MTLTexture> const *tex, int ntex,
                      const struct ssil_params *a)
{
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (target2) {
        rp.colorAttachments[1].texture = target2;
        rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[1].storeAction = MTLStoreActionStore;
    }
    static const char *const stat_names[] = {"ssil_color", "ssil_filter", "ssil_history", "ssil_upscale"};
    BLRender *e = stat_render(rp, stat_names[kind]);
    [e setRenderPipelineState:ssil_pipeline(kind)];
    for (int i = 0; i < ntex; i++) [e setFragmentTexture:tex[i] atIndex:(NSUInteger)i];
    [e setFragmentBytes:a length:sizeof *a atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// The bounced light's source (ssil_vol0, ssil_vol): its light and its facing, SSIL_LEVELS
// levels at a quarter of the full resolution, and the facing and depth of each texel.
static id<MTLTexture> ssil_vol_texture(int i, NSUInteger w, NSUInteger h)
{
    MTLPixelFormat pf = i == 2 ? MTLPixelFormatRGBA32Float : MTLPixelFormatRGBA16Float;
    id<MTLTexture> t = ssil_volume[i];
    if (!t || t.width != w || t.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
        if (i < 2) td.textureType = MTLTextureType3D, td.depth = SSIL_LEVELS;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        t = ssil_volume[i] = [mtl newTextureWithDescriptor:td];
    }
    return t;
}

// Before the occlusion (ao_occlusion gathers the bounced light): the picture the light
// bounces off, from the world view `color` (half resolution), its source made from it
// (returned: its light; ssil_volume[1] its facing), and the occlusion's bounced-light
// parameters in *ap.
static struct ssil_params ssil_frame;
static id<MTLTexture> ssil_before;  // last frame's result (half resolution), bounced on
static unsigned long ssil_before_frame;
static id<MTLTexture> ssil_picture(id<MTLTexture> color, id<MTLTexture> depth, id<MTLTexture> z, id<MTLTexture> albedo,
                                   struct ao_params *ap)
{
    NSUInteger hw = (NSUInteger)ap->half[0], hh = (NSUInteger)ap->half[1];
    struct ssil_params a = {{(float)hw, (float)hh}, {1.0f / (float)hw, 1.0f / (float)hh}, 1 - 0.98f, 0,
                            view_proj.alpha, view_proj.beta, {(float)depth.width, (float)depth.height},
                            (float)taa_pending, 0, 0, 0, view_proj.p00, view_proj.p11};
    int again = ssil_before && ssil_before_frame == frames - 1 && !(taa_pending && taa_reset) &&
                ssil_before.width == hw && ssil_before.height == hh;
    a.feedback = again ? 1.0f : 0;
    id<MTLTexture> picture = ssil_texture(1, MTLPixelFormatRG11B10Float, hw, hh, 0);
    id<MTLTexture> color_in[4] = {color, again ? ssil_before : color, taa_pending ? taa_mv : color, albedo};
    ssil_pass(0, picture, nil, color_in, 4, &a);
    NSUInteger vw = (hw + 1) / 2, vh = (hh + 1) / 2;
    id<MTLTexture> rad = ssil_vol_texture(0, vw, vh), dir = ssil_vol_texture(1, vw, vh), geo = ssil_vol_texture(2, vw, vh);
    static id<MTLComputePipelineState> k0, k1;
    ssil_pipeline(0);  // the library
    kernel_of(ssil_library, @"ssil_vol0", &k0), kernel_of(ssil_library, @"ssil_vol", &k1);
    BLCompute *e = stat_compute("ssil_volume");
    [e setTexture:picture atIndex:0];
    [e setTexture:z atIndex:1];
    [e setTexture:rad atIndex:2];
    [e setTexture:dir atIndex:3];
    [e setTexture:geo atIndex:4];
    MTLSize groups = MTLSizeMake((vw + 7) / 8, (vh + 7) / 8, 1), tg = MTLSizeMake(8, 8, 1);
    [e setBytes:&a length:sizeof a atIndex:0];
    [e setComputePipelineState:k0];
    [e dispatchThreadgroups:groups threadsPerThreadgroup:tg];
    [e setComputePipelineState:k1];
    for (int l = 1; l < SSIL_LEVELS; l++) {
        a.step = (float)l;
        [e setBytes:&a length:sizeof a atIndex:0];
        [e dispatchThreadgroups:groups threadsPerThreadgroup:tg];
    }
    [e endEncoding];
    a.step = 0;
    ssil_frame = a;
    // Godot's settings, in world units (about 39 to the metre): fade out from 2000 to 8000.
    float from = 2000, to = 8000;
    ap->il = 1, ap->il_radius = env_ssil_radius, ap->il_max_px = (float)hw;
    ap->il_level = SSIL_LEVELS - 1;
    ap->fade_mul = -1 / (to - from), ap->fade_add = from / (to - from) + 1;
    return rad;
}

// After the occlusion: its bounced light `out` (ssil_texture 2) added up over frames under
// TAA (the history keeps the sums before the filter), filtered (ssil_filter: env_ssil_blur
// passes, 1, 2, 4, 8 ... pixels apart), and brought to full resolution for post_apply.
static id<MTLTexture> ssil_run(id<MTLTexture> out, id<MTLTexture> edges, id<MTLTexture> z, id<MTLTexture> depth)
{
    (void)edges;
    NSUInteger hw = z.width, hh = z.height;
    struct ssil_params a = ssil_frame;
    id<MTLTexture> pong = ssil_texture(3, MTLPixelFormatRGBA16Float, hw, hh, 0), moments = nil;
    a.first = 1;
    if (taa_pending) {
        static unsigned long last;
        static int which;
        id<MTLTexture> prev = ssil_texture(5 + which, MTLPixelFormatRGBA16Float, hw, hh, 0);
        id<MTLTexture> next = ssil_texture(6 - which, MTLPixelFormatRGBA16Float, hw, hh, 0);
        id<MTLTexture> mprev = ssil_texture(9 + which, MTLPixelFormatRG32Float, hw, hh, 0);
        id<MTLTexture> mnext = ssil_texture(10 - which, MTLPixelFormatRG32Float, hw, hh, 0);
        id<MTLTexture> zprev = ssil_texture(8, MTLPixelFormatR32Float, hw, hh, 0);
        if (last == frames - 1 && !taa_reset) {
            id<MTLTexture> hist_in[6] = {out, prev, taa_mv, z, zprev, mprev};
            ssil_pass(2, next, mnext, hist_in, 6, &a);
            a.first = 2, moments = mnext;
        } else {
            // A fresh start: the history is this frame's alone, one frame (use_mv -1).
            id<MTLTexture> hist_in[6] = {out, out, taa_mv, z, z, out};
            struct ssil_params b = a;
            b.use_mv = -1;
            ssil_pass(2, next, mnext, hist_in, 6, &b);
            a.first = 2, moments = mnext;
        }
        BLCompute *blit = stat_compute(__func__);
        [blit copyFromTexture:z toTexture:zprev];
        [blit endEncoding];
        out = next, which ^= 1, last = frames;
    }
    for (int i = 0; i < env_ssil_blur; i++) {
        id<MTLTexture> filter_in[3] = {out, z, moments ? moments : out};
        id<MTLTexture> dst = i ? (out == pong ? ssil_texture(2, MTLPixelFormatRGBA16Float, hw, hh, 0) : pong) : pong;
        a.step = (float)(1 << i);
        ssil_pass(1, dst, nil, filter_in, 3, &a);
        a.first = 0;
        out = dst;
    }
    ssil_before = out, ssil_before_frame = frames;
    id<MTLTexture> full = ssil_texture(7, MTLPixelFormatRGBA16Float, depth.width, depth.height, 0);
    id<MTLTexture> up_in[3] = {out, z, depth};
    ssil_pass(3, full, nil, up_in, 3, &a);
    return full;
}

// The open map's glowing materials, by texture name (materials/..., lower case): its world
// faces' and its static props' that are drawn unlit or lit from within (bl_bsp_texdata glow,
// bl_glow), so the surfaces' colour can mark them (d3d_ps_params glow) and the global
// illumination take them for lights. Made once a map's world has been read (bl_rebake_get).
static NSDictionary<NSString *, NSNumber *> *glow_names;
static int glow_names_gen = -1;
static void glow_names_update(void)
{
    int gen = bl_rebake_gen();
    if (glow_names_gen == gen) return;
    const struct bl_rebake *r = bl_rebake_get(1, 1);
    if (!r || !r->world) return;
    const struct bl_bsp_world *w = r->world;
    NSMutableDictionary<NSString *, NSNumber *> *d = [NSMutableDictionary new];
    for (int i = 0; i < w->ntexdata; i++) {
        const struct bl_bsp_texdata *t = &w->texdata[i];
        if (!t->glow || !t->texture[0]) continue;
        NSString *n = [[@"materials/" stringByAppendingString:@(t->texture)] lowercaseString];
        d[[n stringByReplacingOccurrencesOfString:@"\\" withString:@"/"]] = @(t->glow);
    }
    for (int i = 0; w->glow && i < w->glow->ntris; i++) {
        NSString *n = [@(w->glow->textures[w->glow->tex[i]]) lowercaseString];
        n = [n stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if (!d[n]) d[n] = @(w->glow->kind[i]);
    }
    glow_names = d, glow_names_gen = gen;
    fprintf(stderr, "[gi] %s: %lu glowing materials\n", w->name, (unsigned long)d.count);
}

// Whether texture t's material glows on the open map (1 whole, 2 where its alpha says, 0 not).
static int texture_glow(struct obj *t)
{
    if (!t || t->type != OBJ_TEXTURE || !t->tex_name) return 0;
    int gen = bl_rebake_gen();
    if (t->glow_gen == gen) return t->glow;
    if (glow_names_gen != gen) return 0;
    t->glow = [glow_names[[@(t->tex_name) lowercaseString]] intValue], t->glow_gen = gen;
    return t->glow;
}

// --- screen-space global illumination ------------------------------------------------
//
// The options' "Global Illumination" (BL_GI): light thrown from everything on screen onto everything near it,
// across the whole screen, so a sign lights the pavement under it, a red neon the wall and
// the people beside it, a lit doorway the alley. Built in the way of the screen-space ray
// traced GI shaders now standard in post-processing, in its own passes (Bounced Light is
// separate and unchanged; the occlusion is XeGTAO's and untouched):
//
// 1. The light (gi_vol0, gi_vol): the world view brought to light units, its highlights
//    expanded (gi_expand: what the game drew white was a light many times brighter than a
//    white wall), at a quarter of the full resolution as first-order spherical harmonics
//    per colour, so each texel knows which way its light faces; then four levels more,
//    each blurred twice as wide only over its own surface (taps weighted by how near they
//    lie to its plane), so a far sample reads light blurred to its size that never bleeds
//    across the edge of something in front. The sky gives none. What glows (signs, lit
//    windows: the open map's materials drawn unlit or lit from within, glow_names, marked
//    in the surfaces' colour by bl_glow_tag) is a light however dim the game drew it: its
//    colour times BL_GI_GLOW. Last frame's gathered light, followed back along the motion,
//    is given back off each surface's colour too (at most 80% of it a bounce, so it stays
//    bounded): a second bounce, so a sign's light on a wall goes on to the road. The levels
//    are layers of 2D arrays, so a step reads one level (bilinear), the level nearest its
//    size; the steps' lengths turn each frame, so the levels between show over frames.
// 2. The gather (gi_trace, half resolution): GI_SLICES slices a pixel, turned each frame
//    under TAA, each stepped out to the screen's edge on both sides, the steps spaced out
//    exponentially (dense near, sparse far), the far ones reading the smaller depth copies
//    (ao_depth_copies). Each step's depth makes a sector of the pixel's hemisphere (64 a
//    slice, equal in cosine-weighted light) that it covers, from its front to its front
//    plus a thickness that grows with its distance from the camera (Therrien, Levesque and
//    Gilet 2023's visibility bitmasks); its light counts only for the sectors it is the
//    first to cover, so what is nearer hides what lies behind it, and only from what faces
//    the pixel (the harmonics evaluated towards it). Where two steps in a row lie on the same
//    surface, the sectors between them count as covered too, half by each, so a sign or a
//    window counts for all it covers, not only where a step lands. The result is the mean
//    light reaching the pixel, cosine-weighted.
// 3. The history (gi_history, under TAA): followed back along the camera's motion vectors,
//    dropped where the depth there differs (something moved in or out from behind), kept
//    within two standard deviations of this frame's 3x3, averaged over up to GI_FRAMES
//    frames, with its brightness's mean and mean square for the filter.
// 4. The filter (gi_filter, GI_PASSES passes): edge-avoiding a-trous 3x3 taps 1, 2, 4, 8 and
//    16 pixels apart, each weighted by how near it lies to this pixel's plane, how alike
//    its facing is and how close its brightness is in the noise left (Schied et al. 2017's
//    variance guidance), the first pass keeping this pixel within its taps' range. The last
//    scales it by BL_GI_STRENGTH and fades it out with distance.
// 5. To full resolution (gi_upscale), guided by the depth buffer, with the traced light from
//    what glows out of the gather's sight added first where the map has its surfaces for
//    rays (rc_run, "radiance cascades"; the sign's light stays on the street as it leaves
//    the screen); then post_apply lights
//    each pixel by it: in light units the picture less most of the game's flat light (what
//    light a pixel has up to a low level; BL_GI_AMBIENT of it stays), which the gather gives
//    back from the directions it comes from, plus the gathered light times the surface's own
//    colour (albedo_texture), characters included. BL_GI=show: the gathered light alone, on
//    grey.

#define GI_PASSES 5
#define GI_LEVELS 5  // as in gi_source

struct gi_params {
    float hsize[2], qsize[2];  // half and quarter resolution sizes
    float p00, p11;            // projection scales in x and y
    float alpha, beta;         // the depth buffer to view depth: beta / (d - alpha)
    float frame;               // turns the slices each frame (under TAA; 0 without)
    float thickness;           // a sample's depth taken to reach this share of its distance further
    float level;               // gi_vol: the level it makes
    float step;                // gi_filter: its taps' spacing in pixels
    float strength;            // gi_filter's last pass: the light times this
    float fade_mul, fade_add;  // fades out with view depth w: saturate(w * fade_mul + fade_add)
    float use_mv;              // gi_history: 1 last frame's followed back; -1 a fresh start
    float last, first;         // gi_filter: the last pass; the first
    float glow;                // gi_vol0: what glows gives off its colour times this (BL_GI_GLOW)
    float bounce;              // gi_vol0: last frame's light, given back off the surfaces this much (0 none)
    float traced;              // gi_upscale: the traced light from what glows out of sight (rc_light) times this (0 none)
};

static NSString *const gi_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct GP { float2 hsize, qsize; float p00, p11, alpha, beta, frame, thickness, level, step, strength,\n"
     "            fade_mul, fade_add, use_mv, last, first, glow, bounce, traced; };\n"
     "constant float3 Y = float3(0.2126, 0.7152, 0.0722);\n"
     "constant int GI_SLICES = 2, GI_STEPS = 24, GI_LEVELS = 5;  // GI_STEPS: a side, out to the screen's edge\n"
     "constant float GI_FRAMES = 24.0;\n"
     "static float3 finite_or_0(float3 v) { return select(v, float3(0.0), !isfinite(v)); }\n"
     // The world view in light units: linear, highlights expanded (white is 20 times a
     // white wall's light), and back.
     "static float3 gi_expand(float3 c) {\n"
     "    float3 l = saturate(select(pow((max(c, 0.0) + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045));\n"
     "    return l / (1.05 - l); }\n"
     "static float3 gi_compress(float3 e) {\n"
     "    float3 l = 1.05 * e / (1.0 + max(e, 0.0));\n"
     "    return select(1.055 * pow(l, 1.0 / 2.4) - 0.055, l * 12.92, l <= 0.0031308); }\n"
     // View-space positions from the half-resolution view depth (0 the sky: very far), the
     // facing from the neighbours (the nearer side of an edge), towards the camera.
     "static float3 vpos(constant GP &a, float2 c, float w) {\n"
     "    float2 ndc = float2(c.x * 2.0 / a.hsize.x - 1.0, 1.0 - c.y * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     "static float3 hat(constant GP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    return vpos(a, float2(p) + 0.5, w <= 0.0 ? 1e6 : w); }\n"
     "static float3 hnormal(constant GP &a, texture2d<float> zt, int2 p, float3 P) {\n"
     "    float3 l = hat(a, zt, p - int2(1, 0)), r = hat(a, zt, p + int2(1, 0));\n"
     "    float3 u = hat(a, zt, p - int2(0, 1)), b = hat(a, zt, p + int2(0, 1));\n"
     // (At the screen's edge one side is this pixel itself: the other.)
     "    float3 dl = P - l, dr = r - P, du = P - u, db = b - P;\n"
     "    float3 dx = (abs(dr.z) < abs(dl.z) && dot(dr, dr) > 0.0) || dot(dl, dl) == 0.0 ? dr : dl;\n"
     "    float3 dy = (abs(db.z) < abs(du.z) && dot(db, db) > 0.0) || dot(du, du) == 0.0 ? db : du;\n"
     "    float3 N = cross(dx, dy);\n"
     "    N = dot(N, N) > 1e-20 ? normalize(N) : normalize(-P);\n"
     "    return dot(N, P) > 0.0 ? -N : N; }\n"
     "static float plane_w(float3 P, float3 N, float3 P0, float3 N0, float z0) {\n"
     "    float pd = max(abs(dot(P - P0, N0)), abs(dot(P - P0, N))) / z0 * 16.0;\n"
     "    return exp(-pd * pd); }\n"
     "static float4 sh_basis(float3 n) { return float4(0.282095, 0.488603 * n); }\n"
     // A texel's light towards direction d: the harmonics convolved with the clamped cosine,
     // over a single surface's when it faces d (so a surface seen head-on gives its light).
     "static float sh_towards(float4 sh, float3 d) { return max(0.886227 * sh.x + 1.023327 * dot(sh.yzw, d), 0.0) / 0.75; }\n"
     // 1. Level 0: each 2x2 of half-resolution pixels (the picture between them), weighted
     // by how near each lies to the plane of the nearest of them; geo: that one's facing and
     // view depth (w 0: all sky).
     "kernel void gi_vol0(texture2d<float> pic [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                    texture2d_array<float, access::read_write> sr [[texture(2)]],\n"
     "                    texture2d_array<float, access::read_write> sg [[texture(3)]],\n"
     "                    texture2d_array<float, access::read_write> sb [[texture(4)]],\n"
     "                    texture2d<float, access::write> geo [[texture(5)]], texture2d<float> alb [[texture(6)]],\n"
     "                    texture2d<float> last [[texture(7)]], texture2d<float> mv [[texture(8)]],\n"
     "                    constant GP &a [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= sr.get_width() || g.y >= sr.get_height()) return;\n"
     "    constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "    int2 hs = int2(a.hsize) - 1, b = int2(g) * 2, c = b;\n"
     "    float zc = 1e30;\n"
     "    for (int k = 0; k < 4; k++) {\n"
     "        int2 q = min(b + int2(k & 1, k >> 1), hs);\n"
     "        float z = zt.read(uint2(q)).x;\n"
     "        if (z > 0.0 && z < zc) zc = z, c = q;\n"
     "    }\n"
     "    if (zc > 1e29) {\n"
     "        sr.write(float4(0.0), g, 0), sg.write(float4(0.0), g, 0), sb.write(float4(0.0), g, 0), geo.write(float4(0.0), g);\n"
     "        return;\n"
     "    }\n"
     "    float3 P0 = hat(a, zt, c), N0 = hnormal(a, zt, c, P0);\n"
     "    float4 r = 0.0, gg = 0.0, bb = 0.0;\n"
     "    float ws = 0.0;\n"
     "    for (int k = 0; k < 4; k++) {\n"
     "        int2 q = min(b + int2(k & 1, k >> 1), hs);\n"
     "        if (zt.read(uint2(q)).x <= 0.0) continue;\n"
     "        float3 P = hat(a, zt, q), N = hnormal(a, zt, q, P);\n"
     "        float3 c = pic.sample(ls, (float2(q) + 0.5) / a.hsize).rgb, L = finite_or_0(gi_expand(c));\n"
     // What glows (a sign, a lit window: bl_glow_tag's mark in the surfaces' colour) is a
     // light, however dim the game drew it: its colour times a.glow.
     "        uint2 f = uint2(min(q * 2, int2(alb.get_width(), alb.get_height()) - 1));\n"
     "        float4 ab = alb.read(f);\n"
     "        if (ab.a > 0.085 && ab.a < 0.165)\n"
     "            L = max(L, a.glow * select(pow((max(c, 0.0) + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045));\n"
     // A second bounce: the light last frame's gather brought here (followed back along the
     // camera's motion; its strength taken off, so each bounce keeps at most a.bounce of what
     // the surface's colour gives back and it stays bounded), off the surface's colour.
     "        if (a.bounce > 0.0 && ab.a > 0.0) {\n"
     "            float2 lq = (float2(q) + 0.5) / a.hsize + (a.use_mv > 0.0 ? mv.read(f).xy : float2(0.0));\n"
     "            if (all(lq >= 0.0) && all(lq <= 1.0))\n"
     "                L += finite_or_0(last.sample(ls, lq).rgb) * (a.bounce / max(a.strength, 1e-3))\n"
     "                     * pow(saturate(ab.rgb), 2.2);\n"
     "        }\n"
     "        float w = plane_w(P, N, P0, N0, zc);\n"
     "        float4 s = sh_basis(N) * w;\n"
     "        r += s * L.r, gg += s * L.g, bb += s * L.b, ws += w;\n"
     "    }\n"
     "    ws = 1.0 / max(ws, 1e-6);\n"
     "    sr.write(r * ws, g, 0), sg.write(gg * ws, g, 0), sb.write(bb * ws, g, 0);\n"
     "    geo.write(float4(N0, zc), g); }\n"
     // Level k: level k - 1's 3x3 taps 2^(k-1) texels apart, weighted by the plane through this one.
     "kernel void gi_vol(texture2d_array<float, access::read_write> sr [[texture(2)]],\n"
     "                   texture2d_array<float, access::read_write> sg [[texture(3)]],\n"
     "                   texture2d_array<float, access::read_write> sb [[texture(4)]],\n"
     "                   texture2d<float> geo [[texture(5)]], constant GP &a [[buffer(0)]],\n"
     "                   uint2 g [[thread_position_in_grid]]) {\n"
     "    int2 vs = int2(sr.get_width(), sr.get_height());\n"
     "    if (int(g.x) >= vs.x || int(g.y) >= vs.y) return;\n"
     "    uint k = uint(a.level);\n"
     "    float4 g0 = geo.read(g);\n"
     "    if (g0.w <= 0.0) { sr.write(float4(0.0), g, k), sg.write(float4(0.0), g, k), sb.write(float4(0.0), g, k); return; }\n"
     "    float3 P0 = vpos(a, float2(g) * 2.0 + 1.0, g0.w);\n"
     "    float4 r = 0.0, gg = 0.0, bb = 0.0;\n"
     "    float ws = 0.0;\n"
     "    int dil = 1 << (k - 1u);\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            int2 q = int2(g) + int2(i, j) * dil;\n"
     "            if (any(q < 0) || any(q >= vs)) continue;\n"
     "            float4 gq = geo.read(uint2(q));\n"
     "            if (gq.w <= 0.0) continue;\n"
     "            float w = plane_w(vpos(a, float2(q) * 2.0 + 1.0, gq.w), gq.xyz, P0, g0.xyz, g0.w);\n"
     "            uint2 t = uint2(q);\n"
     "            r += sr.read(t, k - 1u) * w, gg += sg.read(t, k - 1u) * w, bb += sb.read(t, k - 1u) * w, ws += w;\n"
     "        }\n"
     "    ws = 1.0 / max(ws, 1e-6);\n"
     "    sr.write(r * ws, g, k), sg.write(gg * ws, g, k), sb.write(bb * ws, g, k); }\n"
     // 2. The gather.
     "static float ign(float2 p) { return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))); }\n"
     "static uint range32(uint b0, uint b1) { return b1 <= b0 ? 0u : (b1 - b0 >= 32u ? 0xFFFFFFFFu : ((1u << (b1 - b0)) - 1u) << b0); }\n"
     "static uint2 range64(uint b0, uint b1) {\n"
     "    return uint2(range32(min(b0, 32u), min(b1, 32u)), range32(max(b0, 32u) - 32u, max(b1, 32u) - 32u)); }\n"
     // The view depth at half-resolution pixel q from copy m (0 the full one); c: the centre
     // of the pixel read, in half-resolution pixels.
     "static float zmip(texture2d<float> z0, texture2d<float> z1, texture2d<float> z2, texture2d<float> z3,\n"
     "                  texture2d<float> z4, int m, int2 q, thread float2 &c) {\n"
     "    uint2 r = uint2(q >> m);\n"
     "    c = (float2(r) + 0.5) * float(1 << m);\n"
     "    float w = m == 0 ? z0.read(r).x : m == 1 ? z1.read(r).x : m == 2 ? z2.read(r).x : m == 3 ? z3.read(r).x : z4.read(r).x;\n"
     "    return w <= 0.0 ? 1e6 : w; }\n"
     "kernel void gi_trace(texture2d<float> zt [[texture(0)]], texture2d<float> z1 [[texture(1)]],\n"
     "                     texture2d<float> z2 [[texture(2)]], texture2d<float> z3 [[texture(3)]],\n"
     "                     texture2d<float> z4 [[texture(4)]], texture2d_array<float> sr [[texture(5)]],\n"
     "                     texture2d_array<float> sg [[texture(6)]], texture2d_array<float> sb [[texture(7)]],\n"
     "                     texture2d<float, access::write> o [[texture(8)]],\n"
     "                     texture2d<float, access::write> gn [[texture(9)]], constant GP &a [[buffer(0)]],\n"
     "                     uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= uint(a.hsize.x) || g.y >= uint(a.hsize.y)) return;\n"
     "    int2 p = int2(g), hs = int2(a.hsize) - 1;\n"
     "    float z = zt.read(g).x;\n"
     "    float fade = saturate(z * a.fade_mul + a.fade_add);\n"
     "    if (z <= 0.0 || fade <= 0.0) { o.write(float4(0.0), g), gn.write(float4(0.0, 0.0, 0.0, -1.0), g); return; }\n"
     "    float3 P = hat(a, zt, p), N = hnormal(a, zt, p, P), V = normalize(-P);\n"
     "    gn.write(float4(N, z), g);\n"
     "    float n0 = fract(ign(float2(p)) + a.frame * 0.618034);\n"
     "    float n1 = fract(ign(float2(p.yx) + 17.0) + a.frame * 0.754878);\n"
     "    float n2 = fract(ign(float2(p) + 41.0) + a.frame * 0.569840);\n"
     "    float lmax = max(a.hsize.x, a.hsize.y);\n"
     "    constexpr sampler vs(filter::linear, address::clamp_to_edge);\n"
     "    float3 lit = 0.0;\n"
     "    float wsum = 0.0;\n"
     "    for (int s = 0; s < GI_SLICES; s++) {\n"
     "        float phi = (float(s) + n0) * (M_PI_F / float(GI_SLICES));\n"
     "        float2 omega = float2(cos(phi), -sin(phi));\n"
     "        float3 sdir = float3(cos(phi), sin(phi), 0.0);\n"
     "        float3 ortho = sdir - dot(sdir, V) * V;\n"
     "        float3 axis = normalize(cross(sdir, V));\n"
     "        float3 pn = N - axis * dot(N, axis);\n"
     "        float plen = length(pn);\n"
     "        float cosn = saturate(dot(pn, V) / max(plen, 1e-4));\n"
     // The normal's angle n in the slice as its sine and cosine: a step's horizon angle h
     // (sd times the angle from V, less n) goes into the sectors by sin(h), which comes
     // straight from the cosine x of the angle from V: sd sqrt(1 - x^2) cos n - x sin n,
     // held at sd past the slice's edge (h beyond +-90 degrees).
     "        float cn = cosn, sn = sign(dot(ortho, pn)) * sqrt(max(1.0 - cosn * cosn, 0.0));\n"
     "        uint2 seen = 0u;\n"
     "        float3 got = 0.0;\n"
     "        for (int side = 0; side < 2; side++) {\n"
     "            float sd = side ? -1.0 : 1.0;\n"
     "            float2 o2 = sd * omega, c0 = float2(p) + 0.5;\n"
     "            float2 tx = select(float2(1e30), select((a.hsize - c0) / o2, -c0 / o2, o2 < 0.0), abs(o2) > 1e-5);\n"
     "            float edge = min(tx.x, tx.y), hprev = -1.0;\n"
     "            float3 cprev = 0.0, Pprev = 0.0;\n"
     "            for (int k = 0; k < GI_STEPS; k++) {\n"
     "                if (all(seen == 0xFFFFFFFFu)) break;\n"  // the whole slice covered
     "                float t = (float(k) + n1) / float(GI_STEPS);\n"
     "                float len = 1.0 + float(k) * 0.5 + (exp2(5.0 * t) - 1.0) / 31.0 * lmax;\n"
     "                if (len >= edge) break;\n"
     "                int2 q = clamp(int2(c0 + o2 * len), int2(0), hs);\n"
     "                int m = clamp(int(log2(len) - 3.0), 0, 4);\n"
     "                float2 c;\n"
     "                float w = zmip(zt, z1, z2, z3, z4, m, q, c);\n"
     "                float3 Lp = vpos(a, c, w), d = Lp - P;\n"
     "                float l2 = dot(d, d);\n"
     "                if (l2 < 1e-6) continue;\n"
     "                float3 L = d * rsqrt(l2), Lb = normalize(d + Lp * a.thickness);\n"
     "                float2 x = clamp(float2(dot(L, V), dot(Lb, V)), -1.0, 1.0);\n"
     "                float2 h = select(sd * sqrt(1.0 - x * x) * cn - x * sn, float2(sd), x < -sd * sn);\n"
     "                h = saturate(0.5 + 0.5 * h + (n2 - 0.5) / 64.0);\n"
     // The sectors this step covers: from its front to its back; and where the step before
     // lay on the same surface (near it in space for their depth), the surface between the
     // two as well, the half next to each taken by it, so a sign or a lit window counts for
     // all it covers, not only where a step happens to land.
     "                bool joined = hprev >= 0.0 && distance(Lp, Pprev) < 0.3 * Lp.z;\n"
     "                float mid = joined ? 0.5 * (hprev + h.x) : h.x;\n"
     "                uint2 own = (range64(uint(round(min(h.x, h.y) * 64.0)), uint(round(max(h.x, h.y) * 64.0)))\n"
     "                             | range64(uint(round(min(mid, h.x) * 64.0)), uint(round(max(mid, h.x) * 64.0)))) & ~seen;\n"
     "                seen |= own;\n"
     "                uint2 back = joined ? range64(uint(round(min(mid, hprev) * 64.0)), uint(round(max(mid, hprev) * 64.0))) & ~seen\n"
     "                                    : uint2(0u);\n"
     "                seen |= back;\n"
     "                float3 col = cprev;\n"
     "                if (any(own != 0u)) {\n"
     "                    col = 0.0;\n"
     "                    if (dot(d, N) > 0.0) {\n"
     // The level nearest the step's size (log2 of its length less 2): the steps' lengths
     // turn each frame, so over frames the levels between are met as well.
     "                        uint lev = uint(clamp(log2(len) - 1.5, 0.0, float(GI_LEVELS - 1)));\n"
     "                        float2 uv = c / a.hsize;\n"
     "                        col = float3(sh_towards(sr.sample(vs, uv, lev), -L), sh_towards(sg.sample(vs, uv, lev), -L),\n"
     "                                     sh_towards(sb.sample(vs, uv, lev), -L));\n"
     "                    }\n"
     "                }\n"
     "                uint2 po = popcount(own), pb = popcount(back);\n"
     "                got += col * (float(po.x + po.y) / 64.0) + cprev * (float(pb.x + pb.y) / 64.0);\n"
     "                hprev = h.x, cprev = col, Pprev = Lp;\n"
     "            }\n"
     "        }\n"
     "        lit += plen * got, wsum += plen;\n"
     "    }\n"
     "    o.write(float4(finite_or_0(lit / max(wsum, 1e-4)), 1.0), g); }\n"
     // 3. The history.
     "kernel void gi_history(texture2d<float> cur [[texture(0)]], texture2d<float> hist [[texture(1)]],\n"
     "                       texture2d<float> mv [[texture(2)]], texture2d<float> zt [[texture(3)]],\n"
     "                       texture2d<float> zp [[texture(4)]], texture2d<float> mprev [[texture(5)]],\n"
     "                       texture2d<float, access::write> o [[texture(6)]],\n"
     "                       texture2d<float, access::write> om [[texture(7)]], constant GP &a [[buffer(0)]],\n"
     "                       uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= uint(a.hsize.x) || g.y >= uint(a.hsize.y)) return;\n"
     "    int2 p = int2(g), hs = int2(a.hsize) - 1;\n"
     "    float3 c = finite_or_0(cur.read(g).rgb);\n"
     "    float l = dot(c, Y);\n"
     "    float4 res = float4(c, 1.0);\n"
     "    float2 rm = float2(l, l * l);\n"
     "    float3 s1 = 0.0, s2 = 0.0;\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            float3 v = finite_or_0(cur.read(uint2(clamp(p + int2(i, j), int2(0), hs))).rgb);\n"
     "            s1 += v, s2 += v * v;\n"
     "        }\n"
     "    float3 mu = s1 / 9.0, sdv = sqrt(max(s2 / 9.0 - mu * mu, 0.0)) * 2.0 + 0.01;\n"
     "    float z = zt.read(g).x;\n"
     "    float2 m = mv.read(uint2(min(p * 2, int2(mv.get_width(), mv.get_height()) - 1))).xy;\n"
     "    float2 q = ((float2(p) + 0.5) / a.hsize + m) * a.hsize;\n"
     "    bool ok = a.use_mv > 0.0 && z > 0.0 && all(q >= 0.0) && all(q < a.hsize);\n"
     "    if (ok) {\n"
     "        float zh = zp.read(uint2(clamp(int2(q), int2(0), hs))).x;\n"
     "        ok = zh > 0.0 && abs(zh - z) <= max(0.1 * z, 8.0);\n"
     "    }\n"
     "    if (ok) {\n"
     "        constexpr sampler ls(filter::linear, address::clamp_to_edge);\n"
     "        float4 h = hist.sample(ls, q / a.hsize);\n"
     "        float2 hm = mprev.sample(ls, q / a.hsize).xy;\n"
     "        if (all(isfinite(h)) && all(isfinite(hm))) {\n"
     "            float3 hc = clamp(h.rgb, mu - sdv, mu + sdv);\n"
     "            float n = min(max(h.a, 1.0) + 1.0, GI_FRAMES);\n"
     "            if (length(h.rgb - hc) > 0.05 + 0.5 * dot(hc, Y)) n = min(n, 4.0);\n"
     "            res = float4(mix(hc, c, 1.0 / n), n), rm = mix(hm, rm, 1.0 / n);\n"
     "        }\n"
     "    }\n"
     "    o.write(res, g), om.write(float4(rm, 0.0, 0.0), g); }\n"
     // 4. The filter. src: the light and (first pass) its frames or (later) its variance;
     // gn: facing and depth (w -1 none); mom: the history's brightness moments.
     "kernel void gi_filter(texture2d<float> src [[texture(0)]], texture2d<float> gn [[texture(1)]],\n"
     "                      texture2d<float> mom [[texture(2)]], texture2d<float, access::write> o [[texture(3)]],\n"
     "                      constant GP &a [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= uint(a.hsize.x) || g.y >= uint(a.hsize.y)) return;\n"
     "    int2 p = int2(g), hs = int2(a.hsize) - 1;\n"
     "    float4 g0 = gn.read(g);\n"
     "    if (g0.w <= 0.0) { o.write(float4(0.0), g); return; }\n"
     "    float4 c = src.read(g);\n"
     "    float var;\n"
     "    if (a.first > 0.5) {\n"
     // The variance: the history's over its frames, or with few frames behind it the 3x3's.
     "        float2 m = a.use_mv != 0.0 ? mom.read(g).xy : float2(0.0);\n"
     "        var = max(m.y - m.x * m.x, 0.0);\n"
     "        if (c.a < 4.0) {\n"
     "            float s1 = 0.0, s2 = 0.0;\n"
     "            for (int j = -1; j <= 1; j++)\n"
     "                for (int i = -1; i <= 1; i++) {\n"
     "                    float v = dot(src.read(uint2(clamp(p + int2(i, j), int2(0), hs))).rgb, Y);\n"
     "                    s1 += v, s2 += v * v;\n"
     "                }\n"
     "            var = max(var, max(s2 / 9.0 - s1 * s1 / 81.0, 0.0) * 4.0 / max(c.a, 1.0));\n"
     "        }\n"
     "    } else var = c.a;\n"
     "    float3 P0 = vpos(a, float2(p) + 0.5, g0.w), N0 = g0.xyz;\n"
     "    float l0 = dot(c.rgb, Y), sl = 4.0 * sqrt(var) + 1e-3;\n"
     "    float3 sum = c.rgb * 0.25, lo = float3(1e30), hi = float3(-1e30);\n"
     "    float ws = 0.25, vs = var * 0.0625;\n"
     "    int st = int(a.step);\n"
     "    for (int j = -1; j <= 1; j++)\n"
     "        for (int i = -1; i <= 1; i++) {\n"
     "            if (i == 0 && j == 0) continue;\n"
     "            int2 q = p + int2(i, j) * st;\n"
     "            if (any(q < 0) || any(q > hs)) continue;\n"
     "            float4 gq = gn.read(uint2(q));\n"
     "            if (gq.w <= 0.0) continue;\n"
     "            float4 v = src.read(uint2(q));\n"
     "            float3 d = vpos(a, float2(q) + 0.5, gq.w) - P0;\n"
     "            float dist = mix(abs(dot(d, N0)), length(d), 0.25) / P0.z * 64.0;\n"
     "            float k = (i == 0 || j == 0) ? 0.125 : 0.0625;\n"
     "            float w = k * exp(-dist * dist) * exp((dot(gq.xyz, N0) - 1.0) * 32.0)\n"
     "                      * exp(-abs(dot(v.rgb, Y) - l0) / sl);\n"
     "            float vq = a.first > 0.5 ? var : v.a;\n"
     "            lo = min(lo, v.rgb), hi = max(hi, v.rgb);\n"
     "            sum += v.rgb * w, ws += w, vs += vq * w * w;\n"
     "        }\n"
     "    if (a.first > 0.5 && hi.x > -1e29) sum += (clamp(c.rgb, lo, hi) - c.rgb) * 0.25;\n"
     "    float3 r = sum / ws;\n"
     "    float rv = vs / (ws * ws);\n"
     "    if (a.last > 0.5) {\n"
     "        float fade = saturate(g0.w * a.fade_mul + a.fade_add);\n"
     "        o.write(float4(r * a.strength * fade, fade), g);\n"
     "    } else o.write(float4(r, rv), g); }\n"
     // 5. To full resolution: the four half-resolution pixels around, each weighted by how
     // close its depth is to this pixel's; where none is close, the closest. alpha: how much
     // of the game's flat light it stands for (0 the sky or out of its reach).
     "kernel void gi_upscale(texture2d<float> src [[texture(0)]], texture2d<float> zt [[texture(1)]],\n"
     "                       depth2d<float> dt [[texture(2)]], texture2d<float, access::write> o [[texture(3)]],\n"
     "                       texture2d<float> rcl [[texture(4)]], constant GP &a [[buffer(0)]],\n"
     "                       uint2 g [[thread_position_in_grid]]) {\n"
     "    if (g.x >= o.get_width() || g.y >= o.get_height()) return;\n"
     "    float d = dt.read(g);\n"
     "    if (d >= 0.99999 || d <= 0.0) { o.write(float4(0.0), g); return; }\n"
     "    float w = a.beta / (d - a.alpha);\n"
     "    float2 h = float2(g) * 0.5, t = fract(h);\n"
     "    int2 b = int2(floor(h)), hs = int2(a.hsize) - 1;\n"
     "    float4 sum = 0.0, nearest = 0.0;\n"
     "    float ws = 0.0, best = 1e30;\n"
     "    for (int j = 0; j < 2; j++)\n"
     "        for (int i = 0; i < 2; i++) {\n"
     "            uint2 q = uint2(clamp(b + int2(i, j), int2(0), hs));\n"
     "            float zq = zt.read(q).x;\n"
     "            float dz = abs((zq <= 0.0 ? 1e6 : zq) - w) / w;\n"
     "            float4 v = src.read(q);\n"
     "            if (a.traced > 0.0) v.rgb += finite_or_0(rcl.read(q).rgb) * a.traced;\n"
     "            float bw = (i ? t.x : 1.0 - t.x) * (j ? t.y : 1.0 - t.y);\n"
     "            float k = bw * exp(-dz * 40.0);\n"
     "            sum += v * k, ws += k;\n"
     "            if (dz < best) best = dz, nearest = v;\n"
     "        }\n"
     "    o.write(ws > 1e-4 ? sum / ws : nearest, g); }\n";

static id<MTLLibrary> gi_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:gi_source options:nil error:&error];
        if (!lib) bl_fatal("global illumination shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// The passes' textures, kept between frames: 2D (half or full resolution) and the light's
// three volumes (one per colour, GI_LEVELS layers).
static id<MTLTexture> gi_texture(int i, MTLPixelFormat pf, NSUInteger w, NSUInteger h, NSUInteger depth)
{
    static id<MTLTexture> t[16];
    if (!t[i] || t[i].width != w || t[i].height != h || t[i].pixelFormat != pf) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
        if (depth) td.textureType = MTLTextureType2DArray, td.arrayLength = depth;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

// From post_run: the global illumination for this frame at full resolution (alpha: its
// share of the flat light), from the picture `pic` (post_base), the surfaces' colour `alb`
// (which marks what glows), the half-resolution view depth z and its smaller copies
// (ao_depth_copies, made before) and the depth buffer.
static id<MTLTexture> gi_run(id<MTLTexture> pic, id<MTLTexture> alb, id<MTLTexture> z, id<MTLTexture> depth)
{
    static id<MTLComputePipelineState> kv0, kv, kt, kh, kf, ku;
    id<MTLLibrary> lib = gi_library();
    kernel_of(lib, @"gi_vol0", &kv0), kernel_of(lib, @"gi_vol", &kv), kernel_of(lib, @"gi_trace", &kt);
    kernel_of(lib, @"gi_history", &kh), kernel_of(lib, @"gi_filter", &kf), kernel_of(lib, @"gi_upscale", &ku);
    NSUInteger hw = z.width, hh = z.height, qw = (hw + 1) / 2, qh = (hh + 1) / 2;
    // Fades out from 4000 to 16000 units (about 100 to 400 m).
    float from = 4000, to = 16000;
    struct gi_params a = {{(float)hw, (float)hh}, {(float)qw, (float)qh}, view_proj.p00, view_proj.p11,
                          view_proj.alpha, view_proj.beta, taa_pending ? (float)(frames % 1024) : 0, 0.0625f, 0, 0,
                          env_gi_strength, -1 / (to - from), from / (to - from) + 1, 0, 0, 0, env_gi_glow, 0};
    // Last frame's light (the filter's last pass writes texture 11) for the second bounce.
    static unsigned long gi_last_frame = ~0ul;
    int bounced = gi_last_frame == frames - 1 && !taa_reset;
    id<MTLTexture> last_light = gi_texture(11, MTLPixelFormatRGBA16Float, hw, hh, 0);
    a.bounce = bounced ? 0.8f : 0, a.use_mv = taa_pending && taa_mv ? 1 : 0;
    gi_last_frame = frames;
    id<MTLTexture> sr = gi_texture(0, MTLPixelFormatRGBA16Float, qw, qh, GI_LEVELS);
    id<MTLTexture> sg = gi_texture(1, MTLPixelFormatRGBA16Float, qw, qh, GI_LEVELS);
    id<MTLTexture> sb = gi_texture(2, MTLPixelFormatRGBA16Float, qw, qh, GI_LEVELS);
    id<MTLTexture> geo = gi_texture(3, MTLPixelFormatRGBA32Float, qw, qh, 0);
    id<MTLTexture> raw = gi_texture(4, MTLPixelFormatRGBA16Float, hw, hh, 0);
    id<MTLTexture> gn = gi_texture(5, MTLPixelFormatRGBA16Float, hw, hh, 0);
    MTLSize tg = MTLSizeMake(8, 8, 1);
    MTLSize gq = MTLSizeMake((qw + 7) / 8, (qh + 7) / 8, 1), gh = MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1);
    BLCompute *e = stat_compute("gi_light");
    // 1. The light.
    [e setComputePipelineState:kv0];
    [e setTexture:pic atIndex:0];
    [e setTexture:z atIndex:1];
    [e setTexture:sr atIndex:2];
    [e setTexture:sg atIndex:3];
    [e setTexture:sb atIndex:4];
    [e setTexture:geo atIndex:5];
    [e setTexture:alb atIndex:6];
    [e setTexture:last_light atIndex:7];
    [e setTexture:a.use_mv > 0 ? taa_mv : last_light atIndex:8];
    [e setBytes:&a length:sizeof a atIndex:0];
    [e dispatchThreadgroups:gq threadsPerThreadgroup:tg];
    a.bounce = 0, a.use_mv = 0;
    [e setComputePipelineState:kv];
    for (int l = 1; l < GI_LEVELS; l++) {
        a.level = (float)l;
        [e setBytes:&a length:sizeof a atIndex:0];
        [e dispatchThreadgroups:gq threadsPerThreadgroup:tg];
    }
    // 2. The gather.
    [e endEncoding];
    e = stat_compute("gi_gather");
    [e setComputePipelineState:kt];
    [e setTexture:z atIndex:0];
    for (int i = 0; i < 4; i++) [e setTexture:ao_mips[i] atIndex:(NSUInteger)i + 1];
    [e setTexture:sr atIndex:5];
    [e setTexture:sg atIndex:6];
    [e setTexture:sb atIndex:7];
    [e setTexture:raw atIndex:8];
    [e setTexture:gn atIndex:9];
    [e setBytes:&a length:sizeof a atIndex:0];
    [e dispatchThreadgroups:gh threadsPerThreadgroup:tg];
    // 3. The history, under TAA.
    [e endEncoding];
    e = stat_compute("gi_filter");
    id<MTLTexture> out = raw, moments = nil;
    if (taa_pending) {
        static unsigned long last;
        static int which;
        id<MTLTexture> prev = gi_texture(6 + which, MTLPixelFormatRGBA16Float, hw, hh, 0);
        id<MTLTexture> next = gi_texture(7 - which, MTLPixelFormatRGBA16Float, hw, hh, 0);
        id<MTLTexture> mprev = gi_texture(8 + which, MTLPixelFormatRG32Float, hw, hh, 0);
        id<MTLTexture> mnext = gi_texture(9 - which, MTLPixelFormatRG32Float, hw, hh, 0);
        id<MTLTexture> zprev = gi_texture(10, MTLPixelFormatR32Float, hw, hh, 0);
        int again = last == frames - 1 && !taa_reset;
        a.use_mv = again ? 1 : -1;
        [e setComputePipelineState:kh];
        [e setTexture:raw atIndex:0];
        [e setTexture:again ? prev : raw atIndex:1];
        [e setTexture:taa_mv atIndex:2];
        [e setTexture:z atIndex:3];
        [e setTexture:again ? zprev : z atIndex:4];
        [e setTexture:again ? mprev : raw atIndex:5];
        [e setTexture:next atIndex:6];
        [e setTexture:mnext atIndex:7];
        [e setBytes:&a length:sizeof a atIndex:0];
        [e dispatchThreadgroups:gh threadsPerThreadgroup:tg];
        [e endEncoding];
        BLCompute *blit = stat_compute("gi_depth");
        [blit copyFromTexture:z toTexture:zprev];
        [blit endEncoding];
        e = stat_compute("gi_filter");
        out = next, moments = mnext, which ^= 1, last = frames;
    }
    // 4. The filter.
    [e setComputePipelineState:kf];
    for (int i = 0; i < GI_PASSES; i++) {
        id<MTLTexture> dst = gi_texture(11 + (i & 1), MTLPixelFormatRGBA16Float, hw, hh, 0);
        a.step = (float)(1 << i), a.first = i == 0, a.last = i == GI_PASSES - 1;
        [e setTexture:out atIndex:0];
        [e setTexture:gn atIndex:1];
        [e setTexture:moments ? moments : gn atIndex:2];
        [e setTexture:dst atIndex:3];
        [e setBytes:&a length:sizeof a atIndex:0];
        [e dispatchThreadgroups:gh threadsPerThreadgroup:tg];
        out = dst;
    }
    // 5. To full resolution.
    id<MTLTexture> full = gi_texture(13, MTLPixelFormatRGBA16Float, depth.width, depth.height, 0);
    [e setComputePipelineState:ku];
    [e setTexture:out atIndex:0];
    [e setTexture:z atIndex:1];
    [e setTexture:depth atIndex:2];
    [e setTexture:full atIndex:3];
    // the traced light from what glows out of sight, where rc_run made it this frame
    int traced = rc_light_frame == frames && rc_light.width == hw && rc_light.height == hh;
    [e setTexture:traced ? rc_light : full atIndex:4];
    a.traced = traced ? 1.0f : 0;
    [e setBytes:&a length:sizeof a atIndex:0];
    [e dispatchThreadgroups:MTLSizeMake((full.width + 7) / 8, (full.height + 7) / 8, 1) threadsPerThreadgroup:tg];
    [e endEncoding];
    static int told;
    if (!told) told = 1, fprintf(stderr, "[gi] screen-space global illumination: %lux%lu\n", (unsigned long)hw, (unsigned long)hh);
    return full;
}

// --- radiance cascades ---------------------------------------------------------------------
//
// Global Illumination's light from what glows out of its sight (with BL_GI, where the map has
// its surfaces for rays: lm_bake.h, bl_trace): the light the map's glowing surfaces give off
// (signs, lit windows), which neither the game's lightmaps nor the bake have, traced each
// frame through the map, with the shadows of whatever stands between. The screen-space
// gather (gi_run) sees only what the screen shows, so the sign's light on the street went
// out as the sign left the screen; here a ray that meets a glowing surface the screen shows
// (nothing much nearer in front of it there) brings back nothing, the gather having it, and
// one that meets a glowing surface off the screen or hidden behind something brings back
// its light, added to the gather's (gi_upscale) to light the surfaces in their colour as it
// does. By radiance cascades (Sannikov 2023, "Radiance Cascades: A Novel Approach to
// Calculating Global Illumination"; in 3D with screen-space probes and world-space rays as
// in its 3D follow-ups): probes stand on the screen's surfaces, cascade 0's every RC_S0
// pixels with BL_RC_N0 x BL_RC_N0 directions (equal-area octahedral) reaching BL_RC_T0
// units; each next cascade has its probes twice as far apart, twice the directions to a
// side and rays that start where the last one's ended and reach 4 times further. A ray that
// meets a glowing face brings back its colour (times RC_GLOW), one that meets anything else
// nothing, one that meets nothing passes on what the cascade above saw that way (rc_merge,
// from the top down, each probe from the four of the cascade above round it that lie on its
// surface). Every ray is the same each frame, so nothing speckles or has to settle. Each
// pixel at half resolution then takes cascade 0's light from its four probes over its own
// facing (bumps included), and gi_upscale brings it to full resolution with the gather's.
// Probes RC_S0 pixels apart and BL_RC_CASCADES cascades (out to 768 units: a sign's light
// further off is too faint to see). BL_GI=show shows it with the gather's.

#define RC_S0 16  // cascade 0's probes this many pixels apart
#define RC_GLOW 6.0f  // a glowing texture's light times this: as bright as the gather's from it (BL_GI_GLOW), at the Foxy Boxes sign

struct rc_params {
    float rows[3][4], cam[4];
    float sx, sy, p00, p11, alpha, beta;
    uint32_t s, gw, gh, n, s1, gw1, gh1, n1;
    float t0, t1, glow, bias;
    uint32_t glows;
    uint32_t down, pad[2];  // rc_apply: its pixels this many of the screen's apart
};

static NSString *const rc_source =
    @"#include <metal_stdlib>\n"
     "#include <metal_raytracing>\n"
     "using namespace metal;\n"
     "using namespace raytracing;\n"
     "struct RCP { float4 rows[3], cam; float sx, sy, p00, p11, alpha, beta;\n"
     "             uint s, gw, gh, n, s1, gw1, gh1, n1; float t0, t1, glow, bias; uint glows, down, pad1, pad2; };\n"
     "struct TD { float2 l0, l1, l2, pad; float4 n; };\n"
     "struct GP { float2 uv[3]; uint tex, kind; float scale, pad; };\n"
     // A glowing texture's light where it is met (the ray's width wide: lod).
     "static float3 glow_of(constant RCP &a, texture2d_array<float> gt, uint tex, uint kind, float2 uv, float lod) {\n"
     "    if (tex >= gt.get_array_size()) return 0.0;\n"
     "    constexpr sampler ls(filter::linear, mip_filter::linear, address::repeat);\n"
     "    float4 x = gt.sample(ls, uv, tex, level(lod));\n"
     "    return pow(x.rgb, 2.2) * (kind == 2u ? x.a : 1.0) * a.glow; }\n"
     // Equal-area octahedral directions (Clarberg 2008): every texel the same solid angle.
     "static float3 oct_dir(float2 uv) {\n"
     "    float2 p = uv * 2.0 - 1.0, q = abs(p);\n"
     "    float d = 1.0 - (q.x + q.y), r = 1.0 - abs(d);\n"
     "    float phi = r == 0.0 ? 0.0 : ((q.y - q.x) / r + 1.0) * 0.78539816;\n"
     "    float z = (d < 0.0 ? -1.0 : 1.0) * (1.0 - r * r), s = r * sqrt(max(2.0 - r * r, 0.0));\n"
     "    return float3((p.x < 0.0 ? -1.0 : 1.0) * cos(phi) * s, (p.y < 0.0 ? -1.0 : 1.0) * sin(phi) * s, z); }\n"
     "static float3 to_world(constant RCP &a, float3 v) { return v.x * a.rows[0].xyz + v.y * a.rows[1].xyz + v.z * a.rows[2].xyz; }\n"
     // The world position of pixel px (false: nothing drawn there), and its view depth.
     "static bool world_at(constant RCP &a, depth2d<float> dt, float2 px, thread float3 &P, thread float &z) {\n"
     "    float d = dt.read(uint2(min(px, float2(a.sx, a.sy) - 0.5)));\n"
     "    if (d >= 0.99999 || d <= 0.0) return false;\n"
     "    z = a.beta / (d - a.alpha);\n"
     "    float x = (px.x * 2.0 / a.sx - 1.0) * z / a.p00, y = (1.0 - px.y * 2.0 / a.sy) * z / a.p11;\n"
     "    P = a.cam.xyz + to_world(a, float3(x, y, z));\n"
     "    return z > 0.0; }\n"
     "static float2 probe_px(uint2 q, uint s) { return (float2(q) + 0.5) * float(s); }\n"
     // Whether world position H is on what the screen shows where it falls: nothing much nearer
     // stands in front of it there (the same thing seen from its other side counts).
     "static bool on_screen(constant RCP &a, depth2d<float> dt, float3 H) {\n"
     "    float3 d = H - a.cam.xyz, v = float3(dot(a.rows[0].xyz, d), dot(a.rows[1].xyz, d), dot(a.rows[2].xyz, d));\n"
     "    if (v.z <= 1.0) return false;\n"
     "    float2 px = float2((v.x * a.p00 / v.z + 1.0) * 0.5 * a.sx, (1.0 - v.y * a.p11 / v.z) * 0.5 * a.sy);\n"
     "    if (any(px < 0.0) || px.x >= a.sx || px.y >= a.sy) return false;\n"
     "    float d0 = dt.read(uint2(px));\n"
     "    return d0 < 0.99999 && d0 > 0.0 && a.beta / (d0 - a.alpha) > v.z * 0.94 - 24.0; }\n"
     // The facing at pixel px (world position P): the drawn surface's (surface_texture, bumps
     // included) where it has one, else that of the map's face there (a short ray back from
     // the camera's side), else towards the camera. geo: the face's, or the same.
     "static float3 facing_at(primitive_acceleration_structure acc, device const TD *tris, constant RCP &a,\n"
     "                        texture2d<float> sf, float2 px, float3 P, float z, thread float3 &geo) {\n"
     "    float3 V = normalize(a.cam.xyz - P);\n"
     "    intersector<triangle_data> it;\n"
     "    it.assume_geometry_type(geometry_type::triangle);\n"
     "    float m = 2.0 + 0.004 * z;\n"
     "    auto h = it.intersect(ray(P + V * m, -V, 0.0, 2.0 * m), acc);\n"
     "    geo = V;\n"
     "    if (h.type != intersection_type::none) { geo = tris[h.primitive_id].n.xyz; if (dot(geo, V) < 0.0) geo = -geo; }\n"
     "    float3 s = sf.read(uint2(min(px, float2(a.sx, a.sy) - 0.5))).xyz;\n"
     "    return length(s) > 0.5 ? normalize(to_world(a, s)) : geo; }\n"
     // Each probe of the cascade: its facing (w 1: a probe there).
     "kernel void rc_probe(depth2d<float> dt [[texture(0)]], texture2d<float> sf [[texture(1)]],\n"
     "                     texture2d<float, access::write> pn [[texture(2)]], primitive_acceleration_structure acc [[buffer(0)]],\n"
     "                     device const TD *tris [[buffer(3)]], constant RCP &a [[buffer(6)]], uint2 q [[thread_position_in_grid]]) {\n"
     "    if (q.x >= a.gw || q.y >= a.gh) return;\n"
     "    float2 px = probe_px(q, a.s);\n"
     "    float3 P, geo;\n"
     "    float z;\n"
     "    if (!world_at(a, dt, px, P, z)) { pn.write(0.0, q); return; }\n"
     "    facing_at(acc, tris, a, sf, px, P, z, geo);\n"
     "    pn.write(float4(geo, 1.0), q); }\n"
     // One ray per probe and direction of the cascade: what it meets between t0 and t1
     // (rgb), and 1 in w where it meets nothing.
     "kernel void rc_trace(depth2d<float> dt [[texture(0)]], texture2d<float> pn [[texture(2)]],\n"
     "                     texture2d<float, access::write> out [[texture(4)]], texture2d_array<float> gt [[texture(8)]],\n"
     "                     primitive_acceleration_structure acc [[buffer(0)]], primitive_acceleration_structure gacc [[buffer(5)]],\n"
     "                     constant RCP &a [[buffer(6)]], device const GP *gtris [[buffer(7)]], uint2 t [[thread_position_in_grid]]) {\n"
     "    uint2 q = t / a.n, dq = t % a.n;\n"
     "    if (q.x >= a.gw || q.y >= a.gh) return;\n"
     "    float4 n4 = pn.read(q);\n"
     "    float3 P;\n"
     "    float z;\n"
     "    if (n4.w < 0.5 || !world_at(a, dt, probe_px(q, a.s), P, z)) { out.write(0.0, t); return; }\n"
     "    float3 d = oct_dir((float2(dq) + 0.5) / float(a.n));\n"
     "    if (dot(d, n4.xyz) < -0.2) { out.write(0.0, t); return; }\n"  // into the surface
     "    intersector<triangle_data> it;\n"
     "    it.assume_geometry_type(geometry_type::triangle);\n"
     "    float3 o = P + n4.xyz * (a.bias + 0.002 * z);\n"
     "    auto h = it.intersect(ray(o, d, a.t0, a.t1), acc);\n"
     // What glows (inside a prop's collision shape, perhaps, or behind a window that lets
     // light through, so a little beyond what the ray meets counts): its texture there,
     // blurred to the ray's width.
     "    if (a.glows) {\n"
     "        auto hg = it.intersect(ray(o, d, a.t0, h.type == intersection_type::none ? a.t1 : h.distance + 4.0), gacc);\n"
     "        if (hg.type != intersection_type::none) {\n"
     "            if (on_screen(a, dt, o + d * hg.distance)) { out.write(0.0, t); return; }\n"
     "            GP g = gtris[hg.primitive_id];\n"
     "            float2 b = hg.triangle_barycentric_coord;\n"
     "            float2 uv = g.uv[0] * (1.0 - b.x - b.y) + g.uv[1] * b.x + g.uv[2] * b.y;\n"
     "            float lod = log2(max(hg.distance * 3.545 / float(a.n) * g.scale, 1.0));\n"
     "            out.write(float4(glow_of(a, gt, g.tex, g.kind, uv, lod), 0.0), t);\n"
     "            return;\n"
     "        }\n"
     "    }\n"
     "    out.write(h.type == intersection_type::none ? float4(0.0, 0.0, 0.0, 1.0) : float4(0.0), t); }\n"
     // From the top down: what each ray met nothing along takes what the cascade above saw
     // that way, from its four probes round this one that lie on its surface.
     "kernel void rc_merge(depth2d<float> dt [[texture(0)]], texture2d<float> pn [[texture(2)]],\n"
     "                     texture2d<float> pn1 [[texture(3)]], texture2d<float, access::read_write> cur [[texture(4)]],\n"
     "                     texture2d<float> up [[texture(5)]], constant RCP &a [[buffer(6)]], uint2 t [[thread_position_in_grid]]) {\n"
     "    uint2 q = t / a.n, dq = t % a.n;\n"
     "    if (q.x >= a.gw || q.y >= a.gh) return;\n"
     "    float4 v = cur.read(t);\n"
     "    if (v.w <= 0.0) return;\n"
     "    float4 n4 = pn.read(q);\n"
     "    float3 P;\n"
     "    float z;\n"
     "    if (!world_at(a, dt, probe_px(q, a.s), P, z)) return;\n"
     "    float2 f = (float2(q) + 0.5) * float(a.s) / float(a.s1) - 0.5;\n"
     "    int2 i0 = int2(floor(f));\n"
     "    float2 fr = f - float2(i0);\n"
     "    float tol = max(4.0, 0.03 * z);\n"
     "    float3 sum = 0.0;\n"
     "    float ws = 0.0;\n"
     "    for (int k = 0; k < 4; k++) {\n"
     "        int2 o = int2(k & 1, k >> 1);\n"
     "        int2 qq = clamp(i0 + o, int2(0), int2(a.gw1 - 1, a.gh1 - 1));\n"
     "        if (pn1.read(uint2(qq)).w < 0.5) continue;\n"
     "        float3 Pk;\n"
     "        float zk;\n"
     "        if (!world_at(a, dt, probe_px(uint2(qq), a.s1), Pk, zk)) continue;\n"
     "        float pd = abs(dot(Pk - P, n4.xyz)) / tol;\n"
     "        float w = (o.x ? fr.x : 1.0 - fr.x) * (o.y ? fr.y : 1.0 - fr.y) * exp(-pd * pd) + 1e-6;\n"
     "        uint2 b = uint2(qq) * a.n1 + dq * 2u;\n"
     "        float3 L = up.read(b).rgb + up.read(b + uint2(1, 0)).rgb + up.read(b + uint2(0, 1)).rgb + up.read(b + uint2(1, 1)).rgb;\n"
     "        sum += w * 0.25 * L;\n"
     "        ws += w;\n"
     "    }\n"
     "    if (ws > 0.0) v.rgb += v.w * sum / ws;\n"
     "    cur.write(v, t); }\n"
     // Each pixel (at half resolution, `down` of the screen's apart; gi_upscale brings it to
     // full with the gather's light): the light arriving over its facing, from cascade 0's
     // four probes round it. Its slope from the depth round it (the nearer side each way) for which probes lie on
     // its surface, its facing with the bumps for the light; cascade 0's directions worked
     // out once for the group.
     "kernel void rc_apply(depth2d<float> dt [[texture(0)]], texture2d<float> sf [[texture(1)]], texture2d<float> pn [[texture(2)]],\n"
     "                     texture2d<float> c0 [[texture(4)]], texture2d<float, access::write> out [[texture(6)]],\n"
     "                     constant RCP &a [[buffer(6)]], uint2 p [[thread_position_in_grid]],\n"
     "                     uint li [[thread_index_in_threadgroup]]) {\n"
     "    threadgroup float3 dirs[64];\n"
     "    if (li < a.n * a.n) dirs[li] = oct_dir((float2(li % a.n, li / a.n) + 0.5) / float(a.n));\n"
     "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    if (p.x >= out.get_width() || p.y >= out.get_height()) return;\n"
     "    float3 P;\n"
     "    float z, dn = float(a.down);\n"
     "    float2 px = min((float2(p) + 0.5) * dn, float2(a.sx, a.sy) - 0.5);\n"
     "    if (!world_at(a, dt, px, P, z)) { out.write(0.0, p); return; }\n"
     "    float3 dx[2], dy[2];\n"
     "    for (int k = 0; k < 2; k++) {\n"
     "        float2 ox = float2(k ? dn : -dn, 0.0), oy = float2(0.0, k ? dn : -dn);\n"
     "        float3 Px, Py;\n"
     "        float zx, zy;\n"
     "        dx[k] = (world_at(a, dt, clamp(px + ox, float2(0.5), float2(a.sx, a.sy) - 0.5), Px, zx) ? Px - P : 0.0) * (k ? 1.0 : -1.0);\n"
     "        dy[k] = (world_at(a, dt, clamp(px + oy, float2(0.5), float2(a.sx, a.sy) - 0.5), Py, zy) ? Py - P : 0.0) * (k ? 1.0 : -1.0);\n"
     "    }\n"
     "    float3 ex = length_squared(dx[0]) > 0.0 && (length_squared(dx[1]) == 0.0 || length_squared(dx[0]) < length_squared(dx[1])) ? dx[0] : dx[1];\n"
     "    float3 ey = length_squared(dy[0]) > 0.0 && (length_squared(dy[1]) == 0.0 || length_squared(dy[0]) < length_squared(dy[1])) ? dy[0] : dy[1];\n"
     "    float3 V = normalize(a.cam.xyz - P), geo = cross(ey, ex);\n"
     "    geo = length_squared(geo) > 1e-12 ? normalize(geo) : V;\n"
     "    if (dot(geo, V) < 0.0) geo = -geo;\n"
     "    float3 s = sf.read(uint2(px)).xyz;\n"
     "    float3 N = length(s) > 0.5 ? normalize(to_world(a, s)) : geo;\n"
     "    float2 f = px / float(a.s) - 0.5;\n"
     "    int2 i0 = int2(floor(f));\n"
     "    float2 fr = f - float2(i0);\n"
     "    float tol = max(4.0, 0.03 * z);\n"
     "    float3 E = 0.0;\n"
     "    float ws = 0.0;\n"
     "    for (int k = 0; k < 4; k++) {\n"
     "        int2 o = int2(k & 1, k >> 1);\n"
     "        int2 qq = clamp(i0 + o, int2(0), int2(a.gw - 1, a.gh - 1));\n"
     "        if (pn.read(uint2(qq)).w < 0.5) continue;\n"
     "        float3 Pk;\n"
     "        float zk;\n"
     "        if (!world_at(a, dt, probe_px(uint2(qq), a.s), Pk, zk)) continue;\n"
     "        float pd = abs(dot(Pk - P, geo)) / tol;\n"
     "        float w = (o.x ? fr.x : 1.0 - fr.x) * (o.y ? fr.y : 1.0 - fr.y) * exp(-pd * pd) + 1e-6;\n"
     "        float3 e = 0.0;\n"
     "        for (uint j = 0; j < a.n * a.n; j++) {\n"
     "            uint2 dq = uint2(j % a.n, j / a.n);\n"
     "            e += c0.read(uint2(qq) * a.n + dq).rgb * max(dot(N, dirs[j]), 0.0);\n"
     "        }\n"
     "        E += w * e;\n"
     "        ws += w;\n"
     "    }\n"
     "    out.write(float4(ws > 0.0 ? E * (12.566371 / float(a.n * a.n) / ws) : 0.0, 1.0), p); }\n"
     ;

static id<MTLLibrary> rc_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:rc_source options:nil error:&error];
        if (!lib) bl_fatal("radiance cascades shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// With the Global Illumination, where the open map has its surfaces for rays (asked for
// where its bake has none yet).
static int rc_on(void)
{
    effect_settings();
    if (!env_gi) return 0;
    const struct bl_rebake *rb = bl_rebake_get(1, 1);
    if (rb && rb->bake && !rb->trace) bl_rebake_want_trace();
    return rb && rb->trace && rb->trace->glow_accel;
}

int bl_render_gi(void)
{
    effect_settings();
    return env_gi;
}

// A texture of the cascades', kept between frames.
static id<MTLTexture> rc_texture(int i, MTLPixelFormat pf, NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t[2 * BL_RC_CASCADES + 1];
    if (!t[i] || t[i].width != w || t[i].height != h || t[i].pixelFormat != pf) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

// Traces the cascades into rc_light, for this frame's depth and surfaces (gi_run adds it).
static void rc_run(id<MTLTexture> color, id<MTLTexture> depth, id<MTLTexture> z)
{
    const struct bl_rebake *rb = bl_rebake_get(1, 1);
    const struct bl_trace *tr = rb ? rb->trace : NULL;
    if (!tr || !tr->glow_accel) return;
    static id<MTLComputePipelineState> kp, kt, km, ka;
    id<MTLLibrary> lib = rc_library();
    kernel_of(lib, @"rc_probe", &kp), kernel_of(lib, @"rc_trace", &kt), kernel_of(lib, @"rc_merge", &km);
    kernel_of(lib, @"rc_apply", &ka);
    NSUInteger W = depth.width, H = depth.height;
    struct rc_params a = {0};
    view_lights();  // frame_cam
    memcpy(a.rows, view_rows, sizeof a.rows);
    memcpy(a.cam, frame_cam, 12);
    a.sx = (float)W, a.sy = (float)H, a.p00 = view_proj.p00, a.p11 = view_proj.p11;
    a.alpha = view_proj.alpha, a.beta = view_proj.beta;
    a.glow = RC_GLOW, a.bias = 1.0f, a.glows = tr->glow_accel != nil;
    struct { uint32_t s, gw, gh, n; } cs[BL_RC_CASCADES];
    id<MTLTexture> pn[BL_RC_CASCADES], rad[BL_RC_CASCADES];
    for (int c = 0; c < BL_RC_CASCADES; c++) {
        cs[c].s = RC_S0 << c, cs[c].n = BL_RC_N0 << c;
        cs[c].gw = (uint32_t)((W + cs[c].s - 1) / cs[c].s), cs[c].gh = (uint32_t)((H + cs[c].s - 1) / cs[c].s);
        pn[c] = rc_texture(2 * c, MTLPixelFormatRGBA16Float, cs[c].gw, cs[c].gh);
        rad[c] = rc_texture(2 * c + 1, MTLPixelFormatRGBA16Float, cs[c].gw * cs[c].n, cs[c].gh * cs[c].n);
    }
    id<MTLTexture> light = rc_texture(2 * BL_RC_CASCADES, MTLPixelFormatRGBA16Float, z.width, z.height);
    BLCompute *e = stat_compute("rc_trace");
    [e setAccelerationStructure:tr->accel atIndex:0];
    [e setBuffer:tr->tris offset:0 atIndex:3];
    if (a.glows) [e setAccelerationStructure:tr->glow_accel atIndex:5], [e setBuffer:tr->glow_tris offset:0 atIndex:7];
    [e setTexture:tr->glow_textures atIndex:8];
    [e setTexture:depth atIndex:0];
    [e setTexture:surface_texture(color) atIndex:1];
    MTLSize tg = MTLSizeMake(8, 8, 1);
    for (int c = 0; c < BL_RC_CASCADES; c++) {
        a.s = cs[c].s, a.gw = cs[c].gw, a.gh = cs[c].gh, a.n = cs[c].n;
        a.t0 = c ? bl_rc_reach(c - 1) : 0, a.t1 = bl_rc_reach(c);
        [e setBytes:&a length:sizeof a atIndex:6];
        [e setTexture:pn[c] atIndex:2];
        [e setComputePipelineState:kp];
        [e dispatchThreadgroups:MTLSizeMake((a.gw + 7) / 8, (a.gh + 7) / 8, 1) threadsPerThreadgroup:tg];
        [e setTexture:rad[c] atIndex:4];
        [e setComputePipelineState:kt];
        [e dispatchThreadgroups:MTLSizeMake((a.gw * a.n + 7) / 8, (a.gh * a.n + 7) / 8, 1) threadsPerThreadgroup:tg];
    }
    [e setComputePipelineState:km];
    for (int c = BL_RC_CASCADES - 2; c >= 0; c--) {
        a.s = cs[c].s, a.gw = cs[c].gw, a.gh = cs[c].gh, a.n = cs[c].n;
        a.s1 = cs[c + 1].s, a.gw1 = cs[c + 1].gw, a.gh1 = cs[c + 1].gh, a.n1 = cs[c + 1].n;
        [e setBytes:&a length:sizeof a atIndex:6];
        [e setTexture:pn[c] atIndex:2];
        [e setTexture:pn[c + 1] atIndex:3];
        [e setTexture:rad[c] atIndex:4];
        [e setTexture:rad[c + 1] atIndex:5];
        [e dispatchThreadgroups:MTLSizeMake((a.gw * a.n + 7) / 8, (a.gh * a.n + 7) / 8, 1) threadsPerThreadgroup:tg];
    }
    [e endEncoding];
    // Each pixel's light, from cascade 0.
    e = stat_compute("rc_apply");
    a.s = cs[0].s, a.gw = cs[0].gw, a.gh = cs[0].gh, a.n = cs[0].n, a.down = (uint32_t)((W + z.width / 2) / z.width);
    [e setTexture:depth atIndex:0];
    [e setTexture:surface_texture(color) atIndex:1];
    [e setBytes:&a length:sizeof a atIndex:6];
    [e setTexture:pn[0] atIndex:2];
    [e setTexture:rad[0] atIndex:4];
    [e setTexture:light atIndex:6];
    [e setComputePipelineState:ka];
    [e dispatchThreadgroups:MTLSizeMake((light.width + 7) / 8, (light.height + 7) / 8, 1) threadsPerThreadgroup:tg];
    [e endEncoding];
    rc_light = light, rc_light_frame = frames;
    static int told;
    if (!told) told = 1, fprintf(stderr, "[rc] tracing: %d cascades, cascade 0 %ux%u probes of %u directions\n", BL_RC_CASCADES,
                                 cs[0].gw, cs[0].gh, cs[0].n * cs[0].n);
}

// --- live lamps -----------------------------------------------------------------------------
//
// The Shadows drop-down's "Raytraced" (BL_LIVE_LAMPS, with BL_SHADOWS and the rebaked lighting, for maps whose
// bake has its light less the lamps', lm_bake.h bl_bake_shipped's bounce): the light of the
// map's lamps (bl_bake_lamp: its steady point and spot lights with a fixture you can see)
// falls each frame instead of being baked. The lightmaps then hold everything else (the
// sky, the hidden fills, and all the bounced light, the lamps' included); here each pixel
// of the map's own surfaces (albedo_texture's alpha 0.8: lightmapped) takes each lamp's
// light as the bake gave it off (the same falloff, reach and strength), over its own facing
// (surface_texture, bumps included), with a ray to a point on a ball BL_LIVE_LAMPS_SOFT
// units across round the lamp, a new one each frame for the TAA to blend (shadows crisp
// where they meet their caster, softer further away), stopped by the map's surfaces and
// props (bl_trace's accel) and by the characters as they stand this frame (lamp_capture:
// their skinned draws drawn again, writing their world positions, into a structure built
// each frame). And the lamps' shine on those surfaces (GGX, the surface's roughness, a
// dielectric's 4%), BL_LIVE_LAMPS_SPEC times it. The lamps are picked per 16 x 16 tile
// (those whose reach meets the tile's box), at most LAMP_TILE a tile. Added to the picture
// in the light it is lit in: the game's shaders give a surface its colour times the
// lightmap's light gamma-encoded (bl_lightmap_rebaked), so the picture, decoded, gains the
// colour decoded times the lamps' light. A lamp further than where its light falls under
// LAMP_CUT is left out there. Past white the light rolls off towards LAMP_PEAK times white, its
// colour kept: the game's lightmaps held it at white, and taken as it is a street lamp's pool
// came to several times white and washed the pavement and walls out. The game's own character
// shadows (the shadow atlas's receivers) and the object shadows (pshadow) are not drawn: these
// shadows are theirs. A spot's light falls in the shape of a real fixture's (bl_ies, lm_bake.m's
// ies_shape, lamp_at). BL_LIVE_LAMPS=show: the lamps' light alone.

#define LAMP_TILE 96
#define LAMP_CUT 0.0004f
#define LAMP_PEAK 2.0f
#define LAMP_CAP_MAX (1u << 21)  // character vertices a frame

struct lamp_params {
    float rows[3][4], cam[4];
    float sx, sy, p00, p11, alpha, beta;
    uint32_t nlamps, chars, frame, show;
    float spec, soft, cut, peak;
};

static NSString *const lamp_source =
    @"#include <metal_stdlib>\n"
     "#include <metal_raytracing>\n"
     "using namespace metal;\n"
     "using namespace raytracing;\n"
     "#define LAMP_TILE 96\n"
     "#define LAMP_HEAD 24.0\n"
     "struct LP { float4 rows[3], cam; float sx, sy, p00, p11, alpha, beta; uint nlamps, chars, frame, show;\n"
     "            float spec, soft, cut, peak; };\n"
     "struct BL { float4 o, i, n, sp, att; };\n"  // struct bl_bake_light
     "static uint hash(uint x) { x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16; return x; }\n"
     "static float rnd(thread uint &s) { s = hash(s); return float(s >> 8) * (1.0 / 16777216.0); }\n"
     "static float3 to_world(constant LP &a, float3 v) { return v.x * a.rows[0].xyz + v.y * a.rows[1].xyz + v.z * a.rows[2].xyz; }\n"
     "static float3 to_view(constant LP &a, float3 w) { return float3(dot(a.rows[0].xyz, w), dot(a.rows[1].xyz, w), dot(a.rows[2].xyz, w)); }\n"
     "static float view_z(constant LP &a, float d) { return d >= 0.99999 || d <= 0.0 ? 0.0 : a.beta / (d - a.alpha); }\n"
     "static float3 view_at(constant LP &a, float2 px, float z) {\n"
     "    return float3((px.x * 2.0 / a.sx - 1.0) * z / a.p00, (1.0 - px.y * 2.0 / a.sy) * z / a.p11, z); }\n"
     // A lamp's light at P (direction dir, distance dist) before its facing, as the bake's; a
     // spot with a real fixture's shape (n.w) takes that shape's light at the angle off its
     // axis (i.w degrees of it a degree) instead of the cone's.
     "static float3 lamp_at(device const BL &L, device const float *ies, float3 P, thread float3 &dir, thread float &dist) {\n"
     "    float3 dl = L.o.xyz - P;\n"
     "    float len = length(dl);\n"
     "    dir = dl / max(len, 1e-3), dist = max(len, 1.0);\n"
     "    if (len < 1e-3 || (L.sp.w > 0.0 && dist > L.sp.w)) return 0.0;\n"
     "    float win = 1.0;\n"
     "    if (L.sp.w > 0.0) { float x = dist / L.sp.w; x = 1.0 - x * x * x * x; win = x * x; }\n"
     "    float fall = 1.0 / max(L.att.x + L.att.y * dist + L.att.z * dist * dist, 1e-6);\n"
     "    if (int(L.o.w) == 2) {\n"
     "        float d2 = -dot(dir, L.n.xyz);\n"
     "        if (d2 <= L.sp.y) return 0.0;\n"
     "        if (L.n.w > 0.0) {\n"
     "            float x = min(acos(min(d2, 1.0)) * 57.29578 * L.i.w, 179.0);\n"
     "            device const float *s = ies + (uint(L.n.w) - 1u) * 181u;\n"
     "            uint j = uint(x);\n"
     "            fall *= mix(s[j], s[j + 1u], x - float(j));\n"
     "        } else {\n"
     "            fall *= d2;\n"
     "            if (d2 <= L.sp.x) { float t = (d2 - L.sp.y) / (L.sp.x - L.sp.y); fall *= L.sp.z != 0.0 && L.sp.z != 1.0 ? pow(t, L.sp.z) : t; }\n"
     "        }\n"
     "    }\n"
     "    return L.i.xyz * (fall * win); }\n"
     // (0.1: one that glows as well, bl_glow_tag.)
     "static bool lit_lm(texture2d<float> alb, uint2 p) { float a = alb.read(p).a; return abs(a - 0.8) < 0.012 || abs(a - 0.1) < 0.012; }\n"
     "kernel void lamp_main(depth2d<float> dt [[texture(0)]], texture2d<float> sf [[texture(1)]], texture2d<float> alb [[texture(2)]],\n"
     "                      texture2d<float, access::write> dif [[texture(3)]], texture2d<float, access::write> spc [[texture(4)]],\n"
     "                      primitive_acceleration_structure acc [[buffer(0)]], primitive_acceleration_structure cacc [[buffer(1)]],\n"
     "                      device const BL *L [[buffer(2)]], device const float4 *bound [[buffer(4)]],\n"
     "                      device const float *ies [[buffer(5)]], constant LP &a [[buffer(6)]],\n"
     "                      uint2 p [[thread_position_in_grid]], uint li [[thread_index_in_threadgroup]],\n"
     "                      uint2 tg [[threadgroup_position_in_grid]]) {\n"
     "    threadgroup atomic_uint zlo, zhi, count;\n"
     "    threadgroup ushort list[LAMP_TILE];\n"
     "    if (li == 0) { atomic_store_explicit(&zlo, 0x7f7fffffu, memory_order_relaxed); atomic_store_explicit(&zhi, 0u, memory_order_relaxed);\n"
     "                   atomic_store_explicit(&count, 0u, memory_order_relaxed); }\n"
     "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    bool in = p.x < uint(a.sx) && p.y < uint(a.sy);\n"
     "    float z = in ? view_z(a, dt.read(p)) : 0.0;\n"
     "    bool mine = in && z > 0.0 && lit_lm(alb, p);\n"
     "    if (mine) { atomic_fetch_min_explicit(&zlo, as_type<uint>(z), memory_order_relaxed);\n"
     "                atomic_fetch_max_explicit(&zhi, as_type<uint>(z), memory_order_relaxed); }\n"
     "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    float z0 = as_type<float>(atomic_load_explicit(&zlo, memory_order_relaxed));\n"
     "    float z1 = as_type<float>(atomic_load_explicit(&zhi, memory_order_relaxed));\n"
     // The tile's box in view space, and the lamps whose reach meets it.
     "    if (z1 >= z0) {\n"
     "        float2 n0 = float2(float(tg.x * 16u) * 2.0 / a.sx - 1.0, 1.0 - float(tg.y * 16u + 16u) * 2.0 / a.sy);\n"
     "        float2 n1 = float2(float(tg.x * 16u + 16u) * 2.0 / a.sx - 1.0, 1.0 - float(tg.y * 16u) * 2.0 / a.sy);\n"
     "        float2 s = float2(1.0 / a.p00, 1.0 / a.p11);\n"
     "        float3 lo = float3(min(n0 * s * z0, n0 * s * z1), z0), hi = float3(max(n1 * s * z0, n1 * s * z1), z1);\n"
     "        for (uint i = li; i < a.nlamps; i += 256u) {\n"
     "            float4 b = bound[i];\n"
     "            float3 c = to_view(a, b.xyz - a.cam.xyz);\n"
     "            float3 q = clamp(c, lo, hi);\n"
     "            if (dot(q - c, q - c) > b.w * b.w) continue;\n"
     "            uint k = atomic_fetch_add_explicit(&count, 1u, memory_order_relaxed);\n"
     "            if (k < LAMP_TILE) list[k] = ushort(i);\n"
     "        }\n"
     "    }\n"
     "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
     "    if (!in) return;\n"
     "    if (!mine) { dif.write(0.0, p); spc.write(0.0, p); return; }\n"
     "    uint n = min(atomic_load_explicit(&count, memory_order_relaxed), uint(LAMP_TILE));\n"
     "    float2 px = float2(p) + 0.5;\n"
     "    float3 Pv = view_at(a, px, z), P = a.cam.xyz + to_world(a, Pv), V = normalize(a.cam.xyz - P);\n"
     // The surface's own slope from the depth round it (the nearer side each way), for where
     // the rays start and which side of it a lamp is on; its facing with the bumps for the light.
     "    float3 dx[2], dy[2];\n"
     "    for (int k = 0; k < 2; k++) {\n"
     "        float2 ox = float2(k ? 1.0 : -1.0, 0.0), oy = float2(0.0, k ? 1.0 : -1.0);\n"
     "        float zx = view_z(a, dt.read(uint2(clamp(px + ox, float2(0.5), float2(a.sx, a.sy) - 0.5))));\n"
     "        float zy = view_z(a, dt.read(uint2(clamp(px + oy, float2(0.5), float2(a.sx, a.sy) - 0.5))));\n"
     "        dx[k] = (view_at(a, px + ox, zx > 0.0 ? zx : z) - Pv) * (k ? 1.0 : -1.0);\n"
     "        dy[k] = (view_at(a, px + oy, zy > 0.0 ? zy : z) - Pv) * (k ? 1.0 : -1.0);\n"
     "    }\n"
     "    float3 ex = abs(dx[0].z) < abs(dx[1].z) ? dx[0] : dx[1], ey = abs(dy[0].z) < abs(dy[1].z) ? dy[0] : dy[1];\n"
     "    float3 G = normalize(to_world(a, cross(ey, ex)));\n"
     "    if (dot(G, V) < 0.0) G = -G;\n"
     "    float4 s4 = sf.read(p);\n"
     "    float3 N = length(s4.xyz) > 0.5 ? normalize(to_world(a, s4.xyz)) : G;\n"
     "    float rough = s4.w >= 0.0 ? clamp(s4.w, 0.25, 1.0) : 0.7, al = rough * rough, a2 = al * al;\n"
     "    float NV = max(dot(N, V), 1e-3);\n"
     "    float3 o = P + G * (0.5 + 0.002 * z) + V * 0.25;\n"
     "    intersector<> it;\n"  // shadow rays: whether anything is met, nothing about it

     "    it.assume_geometry_type(geometry_type::triangle);\n"
     "    it.accept_any_intersection(true);\n"
     "    uint seed = hash(p.x * 1973u + p.y * 9277u + a.frame * 26699u);\n"
     "    float3 E = 0.0, S = 0.0;\n"
     "    for (uint j = 0; j < n; j++) {\n"
     "        device const BL &l = L[list[j]];\n"
     "        float3 dir;\n"
     "        float dist;\n"
     "        float3 I = lamp_at(l, ies, P, dir, dist);\n"
     "        float c = dot(N, dir);\n"
     "        if (c <= 0.0 || dot(G, dir) <= 0.0 || max(I.x, max(I.y, I.z)) * c < a.cut) continue;\n"
     // The lamp's own head (its globe, hood and arm round the light) is not lit by it: its
     // light starts inside, past any shadow test, and its random point made the neck blink.
     "        if (dist < LAMP_HEAD + a.soft + 2.0) continue;\n"
     "        float zr = rnd(seed) * 2.0 - 1.0, ph = 6.2831853 * rnd(seed), r = a.soft * pow(rnd(seed), 1.0 / 3.0);\n"
     "        float3 q = l.o.xyz + r * float3(sqrt(1.0 - zr * zr) * cos(ph), sqrt(1.0 - zr * zr) * sin(ph), zr) - o;\n"
     "        float ql = length(q);\n"
     // Nor does that head stop its light.
     "        ray sr(o, q / ql, 0.0, ql - LAMP_HEAD);\n"
     "        if (it.intersect(sr, acc).type != intersection_type::none) continue;\n"
     "        if (a.chars && it.intersect(sr, cacc).type != intersection_type::none) continue;\n"
     "        E += I * c;\n"
     "        float3 H = normalize(dir + V);\n"
     "        float NH = max(dot(N, H), 0.0), VH = max(dot(V, H), 0.0);\n"
     "        float D = a2 / (3.14159265 * pow(NH * NH * (a2 - 1.0) + 1.0, 2.0));\n"
     "        float k = al * 0.5, Gs = (c / (c * (1.0 - k) + k)) * (NV / (NV * (1.0 - k) + k));\n"
     "        float F = 0.04 + 0.96 * pow(1.0 - VH, 5.0);\n"
     "        S += I * (3.14159265 * D * Gs * F / (4.0 * NV));\n"
     "    }\n"
     "    float m = max(E.x, max(E.y, E.z));\n"
     "    if (m > 1.0) E *= (1.0 + (m - 1.0) / (1.0 + (m - 1.0) / (a.peak - 1.0))) / m;\n"
     "    dif.write(float4(E, 0.0), p);\n"
     "    spc.write(float4(S * a.spec, 0.0), p); }\n"
     "struct VO { float4 pos [[position]]; };\n"
     "vertex VO lamp_vs(uint id [[vertex_id]]) {\n"
     "    VO v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     // Onto the picture (read where it is drawn), decoded, plus the colour decoded times the
     // lamps' light and their shine, encoded again; or that light alone.
     "fragment float4 lamp_compose(VO in [[stage_in]], float4 c [[color(0)]], texture2d<float> dif [[texture(0)]],\n"
     "                             texture2d<float> spc [[texture(1)]], texture2d<float> alb [[texture(2)]],\n"
     "                             constant uint &show [[buffer(0)]]) {\n"
     "    uint2 p = uint2(in.pos.xy);\n"
     "    float3 E = dif.read(p).rgb, S = spc.read(p).rgb;\n"
     "    float3 l = pow(alb.read(p).rgb, 2.2) * E + S;\n"
     "    if (show) return float4(pow(l, 1.0 / 2.2), c.a);\n"
     "    if (all(l <= 0.0)) return c;\n"
     "    return float4(pow(pow(max(c.rgb, 0.0), 2.2) + l, 1.0 / 2.2), c.a); }\n";

static id<MTLLibrary> lamp_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:lamp_source options:nil error:&error];
        if (!lib) bl_fatal("live lamps shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

static float env_lamps_spec = -1, env_lamps_soft = 3;
static int lamps_wanted(void)
{
    if (env_lamps_spec < 0) {
        env_lamps_spec = getenv("BL_LIVE_LAMPS_SPEC") ? (float)atof(getenv("BL_LIVE_LAMPS_SPEC")) : 1;
        if (getenv("BL_LIVE_LAMPS_SOFT")) env_lamps_soft = (float)atof(getenv("BL_LIVE_LAMPS_SOFT"));
    }
    effect_settings();
    return env_lamps && env_shadows && env_rebake;
}

// Whether the map open has its lamps live: wanted, and its bake has the light less theirs.
static int lamps_live(const struct bl_rebake *rb)
{
    return lamps_wanted() && rb && rb->bake && rb->bake->bounce && rb->trace && rb->trace->nlamps;
}
static int lamps_now(void) { return lamps_live(bl_rebake_get(0, 1)); }

// Whether a draw lays the game's own shadows (its shadow atlas) on the world view, which the
// live lamps' shadows stand in for: not drawn with them.
static int lamps_skip(const struct d3d_state *s)
{
    if (!shadow_atlas || !s->ps || s->render_target[0] != s->back_buffer) return 0;
    static unsigned long at = ~0ul;
    static int on;
    if (at != frames) at = frames, on = lamps_now();
    if (!on) return 0;
    BLShader *ps = shader_of(s->ps);
    for (int i = 0; i < 8; i++)
        if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] == shadow_atlas) return 1;
    return 0;
}

// The characters' draws this frame (render_draw, skinned ones of the world view) and their
// triangles, each corner a vertex of lamp_capture's list (BLMotionDraw cap_off).
static NSMutableArray<BLMotionDraw *> *lamp_casters;
static NSMutableData *lamp_cap_ix;
static uint32_t lamp_cap_slots;
static unsigned long lamp_casters_frame = ~0ul;

static void lamp_caster_note(BLMotionDraw *m)
{
    if (m->rigid || !m->ib.contents || (!lamps_wanted() && !rtr_wanted())) return;
    if (lamp_casters_frame != frames) {
        lamp_casters_frame = frames, lamp_cap_slots = 0;
        if (!lamp_casters) lamp_casters = [NSMutableArray new], lamp_cap_ix = [NSMutableData new];
        [lamp_casters removeAllObjects], lamp_cap_ix.length = 0;
    }
    int is32 = m->it == MTLIndexTypeUInt32;
    const uint8_t *ix = (const uint8_t *)m->ib.contents + m->io;
    uint32_t lo = UINT32_MAX, hi = 0;
    for (uint32_t i = 0; i < m->ic; i++) {
        uint32_t v = is32 ? ((const uint32_t *)ix)[i] : ((const uint16_t *)ix)[i];
        lo = v < lo ? v : lo, hi = v > hi ? v : hi;
    }
    if (!m->ic || m->ic % 3 || hi - lo >= LAMP_CAP_MAX || lamp_cap_slots + (hi - lo + 1) > LAMP_CAP_MAX) return;
    uint32_t region = lamp_cap_slots;
    lamp_cap_slots += hi - lo + 1;
    m->cap_off = (int32_t)((int64_t)region - lo - m->bv);
    NSUInteger at = lamp_cap_ix.length;
    m->cap_ix = (uint32_t)(at / 4);
    lamp_cap_ix.length += (NSUInteger)m->ic * 4;
    uint32_t *out = (uint32_t *)((uint8_t *)lamp_cap_ix.mutableBytes + at);
    for (uint32_t i = 0; i < m->ic; i++) out[i] = region + (is32 ? ((const uint32_t *)ix)[i] : ((const uint16_t *)ix)[i]) - lo;
    [lamp_casters addObject:m];
}

// The characters drawn again for their world positions, and a structure of their
// triangles built from them; nil when there are none this frame. Once a frame (lamp_chars).
static id<MTLAccelerationStructure> lamp_capture(void)
{
    if (lamp_casters_frame != frames || !lamp_casters.count) return nil;
    lamp_casters_frame = ~0ul;
    static id<MTLBuffer> cap, scratch;
    static id<MTLAccelerationStructure> accel;
    static NSMutableDictionary<NSData *, id> *pipes;
    if (!pipes) pipes = [NSMutableDictionary new];
    if (!cap || cap.length < 16 * (NSUInteger)lamp_cap_slots)
        cap = [mtl newBufferWithLength:16 * (NSUInteger)(lamp_cap_slots + lamp_cap_slots / 2) options:MTLResourceStorageModePrivate];
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.renderTargetWidth = 1, rp.renderTargetHeight = 1, rp.defaultRasterSampleCount = 1;
    BLRender *e = stat_render(rp, "lamp_capture");
    [e setVertexBuffer:zero_buffer offset:0 atIndex:16];
    [e setVertexBuffer:cap offset:0 atIndex:24];
    uint32_t drawn = 0, kept = 0;  // kept: indices of the casters drawn, moved together below
    uint32_t *cap_ix = lamp_cap_ix.mutableBytes;
    for (BLMotionDraw *m in lamp_casters) {
        struct pipe_key pk;
        memset(&pk, 0, sizeof pk);
        pk.vs = m->key.vs, pk.vsv = m->key.vsv;
        pk.vsv.capture = 1, pk.vsv.motion = 0, pk.vsv.smooth_normal = 0, pk.vsv.tess = 0, pk.vsv.strand = 0;
        memcpy(pk.attr, m->key.attr, sizeof pk.attr);
        memcpy(pk.stride, m->key.stride, sizeof pk.stride);
        memcpy(pk.constant, m->key.constant, sizeof pk.constant);
        NSData *kd = [NSData dataWithBytes:&pk length:sizeof pk];
        id p = pipes[kd];
        if (!p) {
            unsigned long waiting = frame_waiting;
            id<MTLFunction> vf = shader_function(m->vs, &pk.vsv);
            if (!vf && frame_waiting != waiting) continue;  // built in the background
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vf;
            d.vertexDescriptor = vertex_descriptor(&pk);
            d.rasterizationEnabled = NO;
            NSError *error = nil;
            p = vf ? [mtl newRenderPipelineStateWithDescriptor:d error:&error] : nil;
            if (!p) fprintf(stderr, "[lamps] a character's pipeline failed: %s\n",
                            error ? error.localizedDescription.UTF8String : "the shader does not compile");
            pipes[kd] = p ? p : [NSNull null];
        }
        if (!p || p == [NSNull null]) continue;
        // its world position from its clip position: the inverse of the view-projection (c8-c11)
        const float(*c)[4] = m->c.bytes;
        double vp[4][4], inv[4][4];
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 4; j++) vp[i][j] = c[8 + i][j];
        if (!invert4d(vp, inv)) continue;
        float capm[5][4] = {{0}};
        for (int i = 0; i < 4; i++)
            for (int j = 0; j < 4; j++) capm[i][j] = (float)inv[i][j];
        capm[4][0] = (float)m->cap_off;
        [e setRenderPipelineState:p];
        for (int b = 0; b < 16; b++)
            if (m->vb[b]) [e setVertexBuffer:m->vb[b] offset:m->vo[b] atIndex:(NSUInteger)b];
        [e setVertexBytes:m->c.bytes length:m->c.length atIndex:20];
        [e setVertexBytes:&m->vp length:sizeof m->vp atIndex:21];
        [e setVertexBytes:capm length:sizeof capm atIndex:25];
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:m->ic indexType:m->it indexBuffer:m->ib
               indexBufferOffset:m->io instanceCount:1 baseVertex:m->bv baseInstance:0];
        // One left out (its shader still being built) wrote no positions: no triangles of it.
        if (kept != m->cap_ix) memmove(cap_ix + kept, cap_ix + m->cap_ix, (size_t)m->ic * 4);
        kept += m->ic, drawn++;
    }
    [e endEncoding];
    if (!drawn) return nil;
    lamp_cap_ix.length = (NSUInteger)kept * 4;
    NSUInteger io;
    id<MTLBuffer> ib = upload(lamp_cap_ix.bytes, lamp_cap_ix.length, &io);
    MTL4AccelerationStructureTriangleGeometryDescriptor *geo = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
    geo.vertexBuffer = (MTL4BufferRange){cap.gpuAddress, 16 * (uint64_t)lamp_cap_slots}, geo.vertexStride = 16;
    geo.vertexFormat = MTLAttributeFormatFloat3;
    geo.indexBuffer = (MTL4BufferRange){ib.gpuAddress + io, lamp_cap_ix.length}, geo.indexType = MTLIndexTypeUInt32;
    geo.triangleCount = lamp_cap_ix.length / 12, geo.opaque = YES;
    MTL4PrimitiveAccelerationStructureDescriptor *ad = [MTL4PrimitiveAccelerationStructureDescriptor new];
    ad.geometryDescriptors = @[ geo ];
    ad.usage = MTLAccelerationStructureUsagePreferFastBuild;
    MTLAccelerationStructureSizes sz = [mtl accelerationStructureSizesWithDescriptor:ad];
    if (!accel || accel.size < sz.accelerationStructureSize)
        accel = [mtl newAccelerationStructureWithSize:sz.accelerationStructureSize + sz.accelerationStructureSize / 2];
    if (!scratch || scratch.length < sz.buildScratchBufferSize)
        scratch = [mtl newBufferWithLength:sz.buildScratchBufferSize + sz.buildScratchBufferSize / 2
                                   options:MTLResourceStorageModePrivate];
    mtl4_track(cap), mtl4_track(ib);
    BLCompute *b = stat_compute("lamp_build");
    [b buildAccelerationStructure:accel descriptor:ad scratch:scratch];
    [b endEncoding];
    static int told;
    if (!told) told = 1, fprintf(stderr, "[lamps] characters' shadows: %u draws, %lu triangles\n", drawn,
                                 (unsigned long)(lamp_cap_ix.length / 12));
    return accel;
}

// This frame's characters for rays (lamp_capture), for the live lamps and the traced reflections.
static id<MTLAccelerationStructure> lamp_chars(void)
{
    static unsigned long at = ~0ul;
    static id<MTLAccelerationStructure> a;
    if (at != frames) at = frames, a = lamp_capture();
    return a;
}

static id<MTLTexture> lamp_texture(int i, NSUInteger w, NSUInteger h)
{
    static id<MTLTexture> t[2];
    if (!t[i] || t[i].width != w || t[i].height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w
                                                                                     height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        t[i] = [mtl newTextureWithDescriptor:td];
    }
    return t[i];
}

// From post_run: the lamps' light and shine added onto `base` (a copy of the world view), for
// this frame's depth, surfaces and colours.
static void lamps_run(id<MTLTexture> base, id<MTLTexture> color, id<MTLTexture> depth)
{
    const struct bl_rebake *rb = bl_rebake_get(0, 1);
    if (!lamps_live(rb)) return;
    const struct bl_trace *tr = rb->trace;
    // Each lamp's centre and how far its light falls before it is under LAMP_CUT (or its
    // reach), for picking them per tile; once per map.
    static id<MTLBuffer> bound;
    // By the map's count too: a later map's trace can land on a freed one's address.
    static const struct bl_trace *bound_of;
    static int bound_gen = -1;
    if (bound_of != tr || bound_gen != rb->gen) {
        bound_of = tr, bound_gen = rb->gen;
        bound = [mtl newBufferWithLength:16 * ((NSUInteger)tr->nlamps + 1) options:MTLResourceStorageModeShared];
        const struct bl_bake_light *l = tr->lamps.contents;
        float (*o)[4] = bound.contents;
        for (int i = 0; i < tr->nlamps; i++) {
            float m = fmaxf(l[i].i[0], fmaxf(l[i].i[1], l[i].i[2])) / LAMP_CUT, a = l[i].att[2], b = l[i].att[1], c = l[i].att[0] - m;
            float d = a > 0 ? (-b + sqrtf(fmaxf(b * b - 4 * a * c, 0))) / (2 * a) : b > 0 ? -c / b : 1e5f;
            if (l[i].sp[3] > 0 && l[i].sp[3] < d) d = l[i].sp[3];
            memcpy(o[i], l[i].o, 12), o[i][3] = fmaxf(d, 1);
        }
    }
    id<MTLAccelerationStructure> chars = lamp_chars();
    static id<MTLComputePipelineState> k;
    id<MTLLibrary> lib = lamp_library();
    kernel_of(lib, @"lamp_main", &k);
    NSUInteger W = depth.width, H = depth.height;
    struct lamp_params a = {0};
    view_lights();  // frame_cam
    memcpy(a.rows, view_rows, sizeof a.rows);
    memcpy(a.cam, frame_cam, 12);
    a.sx = (float)W, a.sy = (float)H, a.p00 = view_proj.p00, a.p11 = view_proj.p11;
    a.alpha = view_proj.alpha, a.beta = view_proj.beta;
    a.nlamps = (uint32_t)tr->nlamps, a.chars = chars != nil, a.frame = (uint32_t)frames, a.show = (uint32_t)env_lamps_show;
    a.spec = env_lamps_spec, a.soft = env_lamps_soft, a.cut = LAMP_CUT, a.peak = LAMP_PEAK;
    id<MTLTexture> dif = lamp_texture(0, W, H), spc = lamp_texture(1, W, H);
    BLCompute *e = stat_compute("lamp_main");
    [e setComputePipelineState:k];
    [e setAccelerationStructure:tr->accel atIndex:0];
    [e setAccelerationStructure:chars ? chars : tr->accel atIndex:1];
    [e setBuffer:tr->lamps offset:0 atIndex:2];
    [e setBuffer:bound offset:0 atIndex:4];
    static id<MTLBuffer> ies;
    if (!ies) ies = [mtl newBufferWithBytes:bl_ies length:sizeof bl_ies options:MTLResourceStorageModeShared];
    [e setBuffer:ies offset:0 atIndex:5];
    [e setBytes:&a length:sizeof a atIndex:6];
    [e setTexture:depth atIndex:0];
    [e setTexture:surface_texture(color) atIndex:1];
    [e setTexture:albedo_texture(color) atIndex:2];
    [e setTexture:dif atIndex:3];
    [e setTexture:spc atIndex:4];
    [e dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e endEncoding];
    static id<MTLRenderPipelineState> pipe;
    static MTLPixelFormat pf;
    if (!pipe || pf != base.pixelFormat) {
        pf = base.pixelFormat;
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:@"lamp_vs"];
        d.fragmentFunction = [lib newFunctionWithName:@"lamp_compose"];
        d.colorAttachments[0].pixelFormat = pf;
        NSError *error = nil;
        pipe = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipe) bl_fatal("live lamps compose: %s", error.localizedDescription.UTF8String);
    }
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = base;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *r = stat_render(rp, "lamp_compose");
    [r setRenderPipelineState:pipe];
    [r setFragmentTexture:dif atIndex:0];
    [r setFragmentTexture:spc atIndex:1];
    [r setFragmentTexture:albedo_texture(color) atIndex:2];
    uint32_t show = (uint32_t)env_lamps_show;
    [r setFragmentBytes:&show length:sizeof show atIndex:0];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [r endEncoding];
    static int told;
    if (!told) told = 1, fprintf(stderr, "[lamps] live: %d lamps, %lux%lu\n", tr->nlamps, (unsigned long)W, (unsigned long)H);
}


// --- traced reflections -------------------------------------------------------------------
//
// The Enhanced tab's "Raytraced Reflections" (BL_RT_REFLECTIONS, which turns the
// reflections on by itself, with or without "Reflections", ssr_on): the
// reflections' rays are traced through the map (bl_trace: the world, displacements, brush
// entities and props, and the characters as they stand this frame, lamp_chars) instead of
// searched for along the screen's depth, so what lies off the screen or behind something
// is reflected too. The trace takes the screen-space trace's place (ssr_trace: the same
// pixels, facing, ray directions and output); the blend over frames, the filter and
// post_apply follow as before. Where a ray meets something the screen shows (the depth there within about 1%
// of where it met), its colour is the picture's there, lit as it is drawn this frame;
// elsewhere it is worked out from the map: the face's texture (a small copy, blurred to
// the ray's width) times the bake's light at that point (bl_trace light), as the game's
// shaders give a lightmapped surface (its colour times the light, gamma-encoded); a prop
// its colour, a character a dark grey, each times the light where the ray started (the
// picture over the surface's colour there). Rays into the sky or nothing within
// RTR_REACH leave the game's cubemap. Maps without a shipped bake have no trace: their
// reflections stay screen-space.

#define RTR_REACH 8000.0f

struct rtr_params {
    float rows[3][4], cam[4];
    float hsize[2], full[2];
    float p00, p11, strength, fresnel, wet, max_dist;
    uint32_t chars, albedo, scale, pad;
    float frame, pad1;  // ssr_params' frame
};

static NSString *const rtr_source =
    @"#include <metal_stdlib>\n"
     "#include <metal_raytracing>\n"
     "using namespace metal;\n"
     "using namespace raytracing;\n"
     "struct RP { float4 rows[3], cam; float2 hsize, full; float p00, p11, strength, fresnel, wet, max_dist;\n"
     "            uint chars, albedo, scale, pad0; float frame, pad1; };\n"
     "struct GF { float4 nd, ts, refl; int w, h; uint offset, flags, lit, pad0, pad1, pad2; };\n"  // lm_bake.m's
     "struct TD { float2 l0, l1, l2, pad; float4 n; };\n"
     "struct TT { float2 uv[3]; uint tex; float scale; };\n"  // bl_trace tri_tex
     "static float3 to_world(constant RP &a, float3 v) { return v.x * a.rows[0].xyz + v.y * a.rows[1].xyz + v.z * a.rows[2].xyz; }\n"
     "static float3 to_view(constant RP &a, float3 w) { return float3(dot(a.rows[0].xyz, w), dot(a.rows[1].xyz, w), dot(a.rows[2].xyz, w)); }\n"
     // As ssr_source's: view-space positions from the half-resolution view depth, the
     // normal from neighbouring depths, the surface facing's roughness.
     "static float3 vpos(constant RP &a, texture2d<float> zt, int2 p) {\n"
     "    p = clamp(p, int2(0), int2(a.hsize) - 1);\n"
     "    float w = zt.read(uint2(p)).x;\n"
     "    if (w <= 0.0) w = 1e6;\n"
     "    float2 ndc = float2((float(p.x) + 0.5) * 2.0 / a.hsize.x - 1.0, 1.0 - (float(p.y) + 0.5) * 2.0 / a.hsize.y);\n"
     "    return float3(ndc.x * w / a.p00, ndc.y * w / a.p11, w); }\n"
     "static float3 vnormal(constant RP &a, texture2d<float> zt, int2 p, float3 P) {\n"
     "    float3 l = vpos(a, zt, p - int2(1, 0)), r = vpos(a, zt, p + int2(1, 0));\n"
     "    float3 u = vpos(a, zt, p - int2(0, 1)), b = vpos(a, zt, p + int2(0, 1));\n"
     "    float3 dx = abs(r.z - P.z) < abs(P.z - l.z) ? r - P : P - l;\n"
     "    float3 dy = abs(b.z - P.z) < abs(P.z - u.z) ? b - P : P - u;\n"
     "    float3 N = normalize(cross(dx, dy));\n"
     "    return dot(N, P) > 0.0 ? -N : N; }\n"
     "static float2 project(constant RP &a, float3 q) {\n"
     "    return float2((q.x * a.p00 / q.z + 1.0) * 0.5 * a.hsize.x, (1.0 - q.y * a.p11 / q.z) * 0.5 * a.hsize.y); }\n"
     "static float surf_class(float w) { return floor((w + 1.5) / 3.0); }\n"
     "static float surf_rough(float w) {\n"
     "    float r = w - 3.0 * surf_class(w); return r < -0.5 ? -1.0 : floor(r * 16.0 + 1e-3) / 15.0; }\n"
     SSR_RAY_SOURCE
     "static float3 lux_rgb9e5(uint v) {\n"
     "    return float3(float(v & 511u), float((v >> 9) & 511u), float((v >> 18) & 511u)) * exp2(float(v >> 27) - 24.0); }\n"
     // The bake's light where a ray meets a face, between its four nearest luxels (as bake_bounce).
     "static float3 luxel_light(device const uint *light, GF g, TD td, float2 b, uint scale) {\n"
     "    float2 l = td.l0 * (1.0 - b.x - b.y) + td.l1 * b.x + td.l2 * b.y;\n"
     "    float u = clamp((l.x + 0.5) * float(scale) - 0.5, 0.0, float(g.w - 1));\n"
     "    float v = clamp((l.y + 0.5) * float(scale) - 0.5, 0.0, float(g.h - 1));\n"
     "    int u0 = min(int(u), g.w - 1), v0 = min(int(v), g.h - 1), u1 = min(u0 + 1, g.w - 1), v1 = min(v0 + 1, g.h - 1);\n"
     "    float fu = u - float(u0), fv = v - float(v0);\n"
     "    uint o = g.offset;\n"
     "    return mix(mix(lux_rgb9e5(light[o + uint(v0 * g.w + u0)]), lux_rgb9e5(light[o + uint(v0 * g.w + u1)]), fu),\n"
     "               mix(lux_rgb9e5(light[o + uint(v1 * g.w + u0)]), lux_rgb9e5(light[o + uint(v1 * g.w + u1)]), fu), fv); }\n"
     // ssr_trace's outputs: c the reflected colour times the confidence and the confidence
     // (-1: not reflective); aux how far the ray went (half-resolution pixels, for the
     // filter's blur; 1e4 no hit), the Fresnel factor, its length in world units, the roughness.
     "kernel void rtr_trace(texture2d<float> zt [[texture(0)]], texture2d<float> info [[texture(1)]],\n"
     "                      texture2d<float> pic [[texture(2)]], texture2d<float> surf [[texture(3)]],\n"
     "                      texture2d<float> wetn [[texture(4)]], texture2d<float> wetm [[texture(5)]],\n"
     "                      texture2d<float> alb [[texture(6)]], texture2d_array<float> wt [[texture(7)]],\n"
     "                      texture2d<float, access::write> oc [[texture(8)]], texture2d<float, access::write> oa [[texture(9)]],\n"
     "                      primitive_acceleration_structure acc [[buffer(0)]], primitive_acceleration_structure cacc [[buffer(1)]],\n"
     "                      device const uint *tri_face [[buffer(2)]], device const GF *faces [[buffer(3)]],\n"
     "                      device const TD *tris [[buffer(4)]], device const TT *ttex [[buffer(5)]],\n"
     "                      device const uint *light [[buffer(6)]], constant RP &a [[buffer(7)]],\n"
     "                      uint2 p [[thread_position_in_grid]]) {\n"
     "    if (p.x >= uint(a.hsize.x) || p.y >= uint(a.hsize.y)) return;\n"
     "    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "    float4 c = float4(0.0, 0.0, 0.0, -1.0), ax = float4(1e4, 1.0, 0.0, -1.0);\n"
     "    float2 uv = (float2(p) + 0.5) / a.hsize;\n"
     "    float4 wn = 0.0;\n"
     "    bool wet = false;\n"
     "    if (a.wet > 0.0) wn = wetn.read(p), wet = wetm.read(p).x > 0.01;\n"
     "    if (zt.read(p).x <= 0.0 || (!wet && (a.strength <= 0.0 || info.sample(s, uv).w < 0.004))) {\n"
     "        oc.write(c, p), oa.write(ax, p);\n"
     "        return;\n"
     "    }\n"
     "    float3 P = vpos(a, zt, int2(p)), G = vnormal(a, zt, int2(p), P), N = G, D = normalize(P);\n"
     "    float4 sf = surf.read(uint2(uv * float2(surf.get_width(), surf.get_height())));\n"
     "    if (wet) N = normalize(wn.xyz), ax.w = wn.w;\n"
     "    else if (dot(sf.xyz, sf.xyz) > 0.5) N = sf.xyz, ax.w = surf_rough(sf.w);\n"
     "    c.w = 0.0, ax.y = 1.0 + a.fresnel * pow(1.0 - saturate(dot(-D, N)), 5.0);\n"
     "    float3 R = ray_dir(D, N, G, ax.w, float2(p) + 0.5, a.frame);\n"
     "    float3 Rw = normalize(to_world(a, R)), o = a.cam.xyz + to_world(a, P) + to_world(a, G) * (0.5 + 0.002 * P.z);\n"
     "    intersector<triangle_data> it;\n"
     "    it.assume_geometry_type(geometry_type::triangle);\n"
     "    auto h = it.intersect(ray(o, Rw, 0.0, a.max_dist), acc);\n"
     "    float t = h.type == intersection_type::none ? a.max_dist : h.distance;\n"
     "    bool ch = false;\n"
     "    if (a.chars) {\n"
     "        auto hc = it.intersect(ray(o, Rw, 0.0, t), cacc);\n"
     "        if (hc.type != intersection_type::none) ch = true, t = hc.distance;\n"
     "    }\n"
     "    GF g;\n"
     "    TD td;\n"
     "    if (!ch) {\n"
     "        if (h.type == intersection_type::none) { oc.write(c, p), oa.write(ax, p); return; }\n"
     "        g = faces[tri_face[h.primitive_id]], td = tris[h.primitive_id];\n"
     // the sky, or the back of a face (inside a wall)
     "        if ((g.flags & 4u) || (g.lit != 2u && dot(Rw, td.n.xyz) > 0.0)) { oc.write(c, p), oa.write(ax, p); return; }\n"
     "    }\n"
     "    float3 H = o + Rw * t, Hv = to_view(a, H - a.cam.xyz), col = 0.0;\n"
     "    bool seen = false;\n"
     "    if (Hv.z > 1.0) {\n"
     "        float2 q = project(a, Hv);\n"
     "        if (all(q >= 0.5) && all(q < a.hsize - 0.5)) {\n"
     "            float sz = zt.read(uint2(q)).x;\n"
     "            if (sz > 0.0 && abs(sz - Hv.z) < 1.0 + 0.01 * Hv.z) col = pic.sample(s, q / a.hsize).rgb, seen = true;\n"
     "        }\n"
     "    }\n"
     "    if (!seen) {\n"
     // The light where the ray starts, for what has none of its own: the picture over the
     // surface's colour there (by brightness).
     "        float Lh = 0.3;\n"
     "        if (a.albedo) {\n"
     "            const float3 Y = float3(0.2126, 0.7152, 0.0722);\n"
     "            float4 ab = alb.sample(s, uv);\n"
     "            float pb = dot(pow(max(pic.sample(s, uv).rgb, 0.0), 2.2), Y), aa = dot(pow(max(ab.rgb, 0.0), 2.2), Y);\n"
     "            if (ab.a > 0.0) Lh = min(pb / max(aa, 0.05), 4.0);\n"
     "        }\n"
     "        float3 L;\n"
     "        if (ch) L = 0.12 * Lh;\n"
     "        else if (g.lit == 2u) L = float3(td.l0, td.l1.x) * Lh;\n"  // a prop
     "        else {\n"
     "            float3 A = g.refl.xyz;\n"
     "            TT tt = ttex[h.primitive_id];\n"
     "            float2 b = h.triangle_barycentric_coord;\n"
     "            if (tt.tex < wt.get_array_size()) {\n"
     "                constexpr sampler ws(filter::linear, mip_filter::linear, address::repeat);\n"
     "                float2 tc = tt.uv[0] * (1.0 - b.x - b.y) + tt.uv[1] * b.x + tt.uv[2] * b.y;\n"
     "                float foot = (P.z + t) * 2.0 / (a.p00 * a.hsize.x);\n"  // the ray's width there
     "                A = pow(wt.sample(ws, tc, tt.tex, level(log2(max(foot * tt.scale, 1.0)))).rgb, 2.2);\n"
     "            }\n"
     "            L = A * (g.lit == 1u ? luxel_light(light, g, td, b, a.scale) : float3(1.0));\n"  // unlit: as it is
     "        }\n"
     "        col = pow(max(L, 0.0), 1.0 / 2.2);\n"
     "    }\n"
     "    ax.x = t * 0.5 * a.hsize.y * a.p11 / (P.z + t), ax.z = t;\n"
     "    oc.write(float4(col, 1.0), p), oa.write(ax, p); }\n";

static int rtr_wanted(void)
{
    effect_settings();
    return env_rtrefl;
}

int bl_render_traces_reflections(void) { return rtr_wanted(); }

// The open map's trace for this frame's reflections, or NULL (not wanted, or the map has
// none ready; one is asked for where its bake has none yet).
static const struct bl_trace *rtr_trace_now(void)
{
    if (!rtr_wanted()) return NULL;
    const struct bl_rebake *rb = bl_rebake_get(1, 1);
    if (rb && rb->bake && !rb->trace) bl_rebake_want_trace();
    const struct bl_trace *tr = rb ? rb->trace : NULL;
    return tr && tr->light && tr->tri_tex && tr->world_textures ? tr : NULL;
}

// From post_run, in ssr_trace's place: the reflections into `out` and `aux` (half
// resolution) from the half-resolution view depth z, the world view `color`'s reflection
// info, facing and colours, and its copy post_base.
static void rtr_run(const struct bl_trace *tr, id<MTLTexture> out, id<MTLTexture> aux, id<MTLTexture> z,
                    id<MTLTexture> color, const struct ssr_params *sp)
{
    static id<MTLLibrary> lib;
    static id<MTLComputePipelineState> k;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:rtr_source options:nil error:&error];
        if (!lib) bl_fatal("traced reflections shader: %s", error.localizedDescription.UTF8String);
    }
    kernel_of(lib, @"rtr_trace", &k);
    id<MTLAccelerationStructure> chars = lamp_chars();
    struct rtr_params a = {0};
    view_lights();  // frame_cam
    memcpy(a.rows, view_rows, sizeof a.rows);
    memcpy(a.cam, frame_cam, 12);
    memcpy(a.hsize, sp->half, sizeof a.hsize), memcpy(a.full, sp->full, sizeof a.full);
    a.p00 = sp->p00, a.p11 = sp->p11, a.strength = sp->strength, a.fresnel = sp->fresnel, a.wet = sp->wet;
    a.max_dist = RTR_REACH, a.chars = chars != nil, a.albedo = albedo_frame == frames, a.scale = (uint32_t)tr->scale;
    a.frame = sp->frame;
    BLCompute *e = stat_compute("rtr_trace");
    [e setComputePipelineState:k];
    [e setTexture:z atIndex:0];
    [e setTexture:info_texture(color) atIndex:1];
    [e setTexture:post_base atIndex:2];
    [e setTexture:ssr_surface atIndex:3];
    [e setTexture:sp->wet > 0 ? wet_normals : ssr_surface atIndex:4];
    [e setTexture:sp->wet > 0 ? wet_amounts : ssr_surface atIndex:5];
    [e setTexture:a.albedo ? albedo_texture(color) : post_base atIndex:6];
    [e setTexture:tr->world_textures atIndex:7];
    [e setTexture:out atIndex:8];
    [e setTexture:aux atIndex:9];
    [e setAccelerationStructure:tr->accel atIndex:0];
    [e setAccelerationStructure:chars ? chars : tr->accel atIndex:1];
    [e setBuffer:tr->tri_face offset:0 atIndex:2];
    [e setBuffer:tr->faces offset:0 atIndex:3];
    [e setBuffer:tr->tris offset:0 atIndex:4];
    [e setBuffer:tr->tri_tex offset:0 atIndex:5];
    [e setBuffer:tr->light offset:0 atIndex:6];
    [e setBytes:&a length:sizeof a atIndex:7];
    [e dispatchThreadgroups:MTLSizeMake((out.width + 7) / 8, (out.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    static int told;
    if (!told) told = 1, fprintf(stderr, "[rtr] traced reflections: %lux%lu, characters %s\n", (unsigned long)out.width,
                                 (unsigned long)out.height, chars ? "in" : "none yet");
}

// --- surface depth --------------------------------------------------------------------------
//
// BL_SURFACE_DEPTH (the Enhanced tab's "Surface Depth", default on): the surfaces with a
// height map (variant surface 2) also write their facing from their slope (disp_texture), and
// the outside corners of walls, steps and frames are rounded from it (bevel_run, below); the
// walls' mortar and other low parts are darker in any light (env_ssdm_cavity). The bricks'
// own depth is the parallax's (ps_pom).

struct ssdm_params {
    float size[2];
    float p00, p11, alpha, beta;
    float most, pad;
};

static int ssdm_on(void) { return env_ssdm && env_pbr && env_pom_depth > 0; }

// --- rounded edges ---------------------------------------------------------------------------
//
// With the surface depth (BL_SURFACE_DEPTH), the outside corners of walls, steps, window
// frames and the like are rounded on the screen: the map's brushes meet at razor edges. Each
// pixel of a surface with a facing (disp_texture: its facing from its slope) looks up to
// BEVEL_R world units away (at most BEVEL_MOST pixels) in eight directions for the nearest
// pixel of another face, one turned more than about 40 degrees from its own, that joins it
// (no gap in depth between them) and falls away behind its plane (an outside corner; inside
// corners and things in front of others are left as they are). Within that distance of the
// edge its colour goes halfway towards the other face's colour, from as far across the edge
// (both sides do it, so the step becomes a smooth turn), and nearest the edge it brightens a
// little, as a rounded corner catches the light. It fades out where BEVEL_R is under two
// pixels. Runs first in post_run, before any effect reads the picture.

#define BEVEL_R 1.5f
#define BEVEL_MOST 10.0f

static NSString *const bevel_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct SP { float2 size; float p00, p11, alpha, beta, most, reach; };\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V bevel_vs(uint id [[vertex_id]]) {\n"
     "    V v; float2 t = float2((id << 1) & 2, id & 2); v.pos = float4(t * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
     "static float3 at(constant SP &a, float2 px, float z) {\n"
     "    return float3((px.x * 2.0 / a.size.x - 1.0) * z / a.p00, (1.0 - px.y * 2.0 / a.size.y) * z / a.p11, z); }\n"
     "static bool inside(constant SP &a, int2 p) { return p.x >= 0 && p.y >= 0 && p.x < int(a.size.x) && p.y < int(a.size.y); }\n"
     "fragment float4 bevel_main(V in [[stage_in]], texture2d<float> col [[texture(0)]], depth2d<float> dt [[texture(1)]],\n"
     "                           texture2d<float> dp [[texture(2)]], constant SP &a [[buffer(0)]]) {\n"
     "    int2 q = int2(in.pos.xy);\n"
     "    float4 s = dp.read(uint2(q));\n"
     "    float d = dt.read(uint2(q));\n"
     "    if (dot(s.xyz, s.xyz) < 0.25 || d >= 0.99999 || d <= 0.0) discard_fragment();\n"
     "    float z = a.beta / (d - a.alpha);\n"
     "    float pw = z / (a.p00 * 0.5 * a.size.x);\n"  // world units across a pixel
     "    float rp = min(a.most / pw, a.reach);\n"
     "    if (!(z > 0.0) || rp < 1.0) discard_fragment();\n"
     "    float3 N = normalize(s.xyz), P = at(a, float2(q) + 0.5, z);\n"
     "    const float2 dirs[8] = { float2(1.0, 0.0), float2(-1.0, 0.0), float2(0.0, 1.0), float2(0.0, -1.0),\n"
     "                             float2(0.7071, 0.7071), float2(-0.7071, 0.7071), float2(0.7071, -0.7071), float2(-0.7071, -0.7071) };\n"
     "    float best = rp; float2 bd = 0.0; float3 bn = 0.0; int2 bq = q;\n"
     "    int n = int(ceil(rp));\n"
     "    for (int i = 0; i < 8; i++)\n"
     "        for (int k = 1; k <= n; k++) {\n"
     "            int2 r = q + int2(round(dirs[i] * float(k)));\n"
     "            if (!inside(a, r)) break;\n"
     "            float4 t = dp.read(uint2(r));\n"
     "            if (dot(t.xyz, t.xyz) < 0.25) break;\n"
     "            float3 Nt = normalize(t.xyz);\n"
     "            if (dot(Nt, N) > 0.77) continue;\n"
     "            float dr = dt.read(uint2(r));\n"
     "            if (dr >= 0.99999 || dr <= 0.0) break;\n"
     "            float3 Q = at(a, float2(r) + 0.5, a.beta / (dr - a.alpha));\n"
     "            float kk = length(float2(r - q));\n"
     "            if (distance(Q, P) > (2.5 * kk + 1.0) * pw || dot(Q - P, N) > -0.05 * pw) break;\n"
     "            if (kk - 0.5 < best) best = kk - 0.5, bd = dirs[i], bn = Nt, bq = r;\n"
     "            break;\n"
     "        }\n"
     "    if (best >= rp) discard_fragment();\n"
     // The other face's colour from as far across the edge, else the first pixel over it.
     "    int2 m = int2(floor(float2(q) + 0.5 + bd * (2.0 * best + 1.0)));\n"
     "    if (!inside(a, m) || dot(normalize(dp.read(uint2(m)).xyz + 1e-6), bn) < 0.95) m = bq;\n"
     "    float u = 1.0 - best / rp, fade = saturate(rp - 1.0);\n"
     "    float4 c = col.read(uint2(q));\n"
     "    float3 o = mix(c.rgb, col.read(uint2(m)).rgb, 0.5 * u * u * (3.0 - 2.0 * u) * fade);\n"
     "    o *= 1.0 + 0.18 * u * u * u * fade;\n"
     "    return float4(o, c.a);\n"
     "}\n";

static id<MTLLibrary> bevel_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:bevel_source options:nil error:&error];
        if (!lib) bl_fatal("rounded edges shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// From post_run, with the world view drawn: the outside corners rounded (see above).
static void bevel_run(id<MTLTexture> color, id<MTLTexture> depth)
{
    NSUInteger w = color.width, h = color.height;
    id<MTLTexture> disp = disp_texture(color);
    if (disp.width != w || disp.height != h) return;
    static id<MTLTexture> copy;
    if (!copy || copy.width != w || copy.height != h || copy.pixelFormat != color.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat width:w
                                                                                     height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        copy = [mtl newTextureWithDescriptor:td];
    }
    struct ssdm_params a = {{(float)w, (float)h}, view_proj.p00, view_proj.p11, view_proj.alpha, view_proj.beta,
                            BEVEL_R, BEVEL_MOST};
    BLCompute *c = stat_compute("bevel");
    [c copyFromTexture:color toTexture:copy];
    [c endEncoding];
    static id<MTLRenderPipelineState> p;
    static MTLPixelFormat pf;
    if (!p || pf != color.pixelFormat) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [bevel_library() newFunctionWithName:@"bevel_vs"];
        pd.fragmentFunction = [bevel_library() newFunctionWithName:@"bevel_main"];
        pd.colorAttachments[0].pixelFormat = pf = color.pixelFormat;
        NSError *error = nil;
        p = [mtl newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!p) bl_fatal("rounded edges pipeline: %s", error.localizedDescription.UTF8String);
    }
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, "bevel");
    [e setRenderPipelineState:p];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, w, h, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, w, h}];
    [e setFragmentTexture:copy atIndex:0];
    [e setFragmentTexture:depth atIndex:1];
    [e setFragmentTexture:disp atIndex:2];
    [e setFragmentBytes:&a length:sizeof a atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// --- the world view's end ----------------------------------------------------------------

// BL_UE_LINK=1 (or a port): the camera, each frame the world is drawn, for the Unreal Engine
// version (unreal/README.md), which draws the same view: one UDP packet to 127.0.0.1 (port
// 47800 unless given): "BLUE", the frame number, then 14 floats: the camera's position and
// its right, up and forward axes, in the game's world units and axes, then the projection's
// p00 and p11 (1 / tan of half the field of view, across and up). Nothing is waited for.
// With BL_UE_PLAY=1 the same packet also goes to port 47802, Unreal's window played in
// (unreal/Plugins/BloodlinesLink), while the editor keeps 47800.
static int ue_play(void)
{
    static int on = -1;
    if (on < 0) on = getenv("BL_UE_PLAY") && strcmp(getenv("BL_UE_PLAY"), "0");
    return on;
}

static void ue_link_send(void)
{
    static int sock = -2;
    static struct sockaddr_in to;
    if (sock == -2) {
        const char *e = getenv("BL_UE_LINK");
        sock = -1;
        if (e && strcmp(e, "0")) {
            sock = socket(AF_INET, SOCK_DGRAM, 0);
            memset(&to, 0, sizeof to);
            to.sin_family = AF_INET, to.sin_port = htons(atoi(e) > 1 ? atoi(e) : 47800);
            to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            if (sock >= 0) fprintf(stderr, "[ue] camera sent to 127.0.0.1:%d\n", ntohs(to.sin_port));
        }
    }
    if (sock < 0) return;
    struct { char magic[4]; uint32_t frame; float cam[3], rows[3][3], p00, p11; } m;
    memcpy(m.magic, "BLUE", 4), m.frame = (uint32_t)frames;
    for (int k = 0; k < 3; k++) {
        m.cam[k] = -(view_rows[0][k] * view_rows[0][3] + view_rows[1][k] * view_rows[1][3] + view_rows[2][k] * view_rows[2][3]);
        for (int r = 0; r < 3; r++) m.rows[r][k] = view_rows[r][k];
    }
    m.p00 = view_proj.p00, m.p11 = view_proj.p11;
    sendto(sock, &m, sizeof m, MSG_DONTWAIT, (const struct sockaddr *)&to, sizeof to);
    if (ue_play() && to.sin_port != htons(47802)) {
        struct sockaddr_in play = to;
        play.sin_port = htons(47802);
        sendto(sock, &m, sizeof m, MSG_DONTWAIT, (const struct sockaddr *)&play, sizeof play);
    }
}

// BL_UE_PLAY=1: what the game draws over the world (its HUD, menus, loading screens, the
// compass) for Unreal's window, which draws the world itself. The world view's picture is
// cleared to transparent black as it ends (post_run), so the back buffer then holds only
// what is drawn over it. Each frame it is copied to one of UE_HUD_RING shared buffers; the
// newest copy the GPU has finished (ue_hud_done) goes to the shared memory "/bl_ue_hud":
// a 64-byte header (struct ue_hud) then the pixels, BGRA, top row first. seq is odd while
// the pixels are being written. The header also says where the game's cursor is and whether
// it shows, and whether the game holds the mouse.
#define UE_HUD_RING 4
#define UE_HUD_MAX (3840u * 2160u * 4u)
struct ue_hud {
    char magic[4];  // "BLHD"
    volatile uint32_t seq;
    uint32_t width, height, frame, cursor_shown, mouse_held;
    int32_t cursor_x, cursor_y;
    uint32_t pad[7];
};
static id<MTLBuffer> ue_hud_ring[UE_HUD_RING];
static unsigned long ue_hud_ring_frame[UE_HUD_RING];
static NSUInteger ue_hud_ring_w[UE_HUD_RING], ue_hud_ring_h[UE_HUD_RING];
static id<MTLSharedEvent> ue_hud_event;  // signalled with each frame's number once it is done
int bl_window_cursor_hidden(void);
void bl_window_get_cursor(uint32_t h, int32_t *x, int32_t *y);

static void ue_hud_send(id<MTLTexture> back)
{
    static struct ue_hud *shm;
    static unsigned long published;
    if (!ue_play() || !back) return;
    if (!shm) {
        shm_unlink("/bl_ue_hud");
        int fd = shm_open("/bl_ue_hud", O_CREAT | O_RDWR, 0600);
        if (fd < 0 || ftruncate(fd, sizeof *shm + UE_HUD_MAX) != 0) {
            fprintf(stderr, "[ue] hud: no shared memory (%s)\n", strerror(errno));
            if (fd >= 0) close(fd);
            return;
        }
        void *p = mmap(NULL, sizeof *shm + UE_HUD_MAX, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        close(fd);
        if (p == MAP_FAILED) return;
        shm = p;
        memcpy(shm->magic, "BLHD", 4);
        ue_hud_event = [mtl newSharedEvent];
        fprintf(stderr, "[ue] hud: shared memory /bl_ue_hud\n");
    }
    // The newest finished copy, once.
    uint64_t done = ue_hud_event.signaledValue;
    int best = -1;
    for (int i = 0; i < UE_HUD_RING; i++)
        if (ue_hud_ring[i] && ue_hud_ring_frame[i] <= done && ue_hud_ring_frame[i] > published &&
            (best < 0 || ue_hud_ring_frame[i] > ue_hud_ring_frame[best]))
            best = i;
    __atomic_fetch_add(&shm->seq, 1, __ATOMIC_ACQ_REL);  // odd: being written; nothing below moves above it
    if (best >= 0) {
        memcpy((uint8_t *)(shm + 1), ue_hud_ring[best].contents, ue_hud_ring_w[best] * ue_hud_ring_h[best] * 4);
        shm->width = (uint32_t)ue_hud_ring_w[best], shm->height = (uint32_t)ue_hud_ring_h[best];
        shm->frame = (uint32_t)ue_hud_ring_frame[best];
        published = ue_hud_ring_frame[best];
    }
    shm->cursor_shown = !bl_window_cursor_hidden() && !bl_input_mouse_exclusive();
    shm->mouse_held = bl_input_mouse_exclusive();
    bl_window_get_cursor(game_window, &shm->cursor_x, &shm->cursor_y);
    __atomic_fetch_add(&shm->seq, 1, __ATOMIC_ACQ_REL);  // even again: everything above is written
    // This frame's copy, into the oldest slot the GPU has finished with.
    if ((NSUInteger)back.width * back.height * 4 > UE_HUD_MAX) return;
    int slot = -1;
    for (int i = 0; i < UE_HUD_RING; i++)
        if (!ue_hud_ring[i] || ue_hud_ring_frame[i] <= done)
            if (slot < 0 || ue_hud_ring_frame[i] < ue_hud_ring_frame[slot]) slot = i;
    if (slot < 0) return;  // all four still on the GPU: this frame's is skipped
    // (the 16-bit back buffer converted into one kept texture: its alpha is whole)
    static id<MTLTexture> conv;
    id<MTLTexture> t = back;
    if (back.pixelFormat != MTLPixelFormatBGRA8Unorm) {
        if (!conv || conv.width != back.width || conv.height != back.height) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:back.width
                                                                                        height:back.height
                                                                                     mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            conv = [mtl newTextureWithDescriptor:td];
        }
        uint32_t r[4] = {0, 0, (uint32_t)back.width, (uint32_t)back.height};
        stretch_draw(back, r, conv, r, 0);
        t = conv;
    }
    if (!ue_hud_ring[slot])
        ue_hud_ring[slot] = [mtl newBufferWithLength:UE_HUD_MAX options:MTLResourceStorageModeShared];
    mtl4_track(ue_hud_ring[slot]);
    BLCompute *blit = stat_compute(__func__);
    [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:ue_hud_ring[slot] destinationOffset:0
      destinationBytesPerRow:t.width * 4 destinationBytesPerImage:t.width * 4 * t.height];
    [blit endEncoding];
    ue_hud_ring_frame[slot] = frames, ue_hud_ring_w[slot] = t.width, ue_hud_ring_h[slot] = t.height;
}

// After the frame's commit: its copy is done when the GPU gets here.
static void ue_hud_committed(void)
{
    if (ue_hud_event) [queue signalEvent:ue_hud_event value:frames];
}

// What the game's next pass on the back buffer draws first: post_apply (its copy of the
// world view and reflections), then the occlusion multiplied in (ao_apply).
static struct ao_params ao_result_params;
#define AO_PEOPLE 0.3f  // the share of the occlusion people take (ao_apply)
static struct ssr_params post_params;

static void hair_run(id<MTLTexture> color, id<MTLTexture> depth);
static void post_run(struct d3d_state *s)
{
    view_state = 2;
    ue_link_send();
    if (ue_play() && s->back_buffer) {  // Unreal draws the world: only what goes over it is kept
        end_pass();
        if (clear_color_target && clear_color_target != s->back_buffer) flush_clear_of(clear_color_target);
        clear_color_target = s->back_buffer, clear_color = MTLClearColorMake(0, 0, 0, 0);
        return;
    }
    if (env_gi) glow_names_update();
    LOG_ONCE("[metal] world view: depth %g + %g / w, scales %g %g\n", view_proj.alpha, view_proj.beta, view_proj.p00,
             view_proj.p11);
    struct obj *bb = s->back_buffer, *ds = s->depth_stencil;
    if (!bb || !ds || clear_color_target == bb || clear_depth_target == ds) return;
    end_pass();
    id<MTLTexture> color = target_texture(bb);
    id<MTLTexture> depth = target_texture(ds);
    if (depth.width != color.width || depth.height != color.height) return;
    planar_run(bb, color);  // planar test
    if (ssdm_on() && disp_frame == frames) bevel_run(color, depth);
    dof_step();
    hair_run(color, depth);
    id<MTLTexture> window = target_full(bb);  // the size the scaler brings it to (None: its own)
    int up = upscaler != UPSCALER_NONE;
    taa_pending = taa_motion(depth, color.width, color.height, up ? window.width : color.width,
                             up ? window.height : color.height);
    mblur_step();
    NSUInteger hw = (color.width + 1) / 2, hh = (color.height + 1) / 2;
    int wet = wet_on() && info_frame == frames;
    int reflect = (ssr_on() || wet) && info_frame == frames, skin = env_sss && info_frame == frames;
    int contact = contact_on() && info_frame == frames;
    // The object shadows' views serve them and the haze's beams.
    int lamps = lamps_now() && surface_frame == frames && albedo_frame == frames;
    int views = ((pshadow_on() && !lamps) || env_fog) && pshadow_ready(), pshadow = pshadow_on() && views && !lamps;
    mist_frame = mist_prepare();
    int haze = env_fog || mist_frame;
    fog_views = nil;
    id<MTLTexture> z = ao_texture(0, MTLPixelFormatR32Float, hw, hh);
    struct ao_params a = {{(float)color.width, (float)color.height}, {(float)hw, (float)hh}, view_proj.alpha,
                          view_proj.beta, view_proj.p00, view_proj.p11, 32, 1.0f / (32 * 32), 0.2f * (float)hh, env_ao_strength, env_ao_thickness, 3.3f,
                          taa_pending ? (float)(frames % 64) : 0, 1, taa_pending ? 2.0f : 3.0f, env_ao_power};
    // The occlusion's own: still pattern, all 3 slices, its own reach (BL_AO_RADIUS; the
    // others, the bounced light's occlusion and the depth copies keep 32).
    struct ao_params ao_a = a;
    ao_a.frame = 0, ao_a.slices = 3, ao_a.radius = env_ao_radius, ao_a.inv_radius2 = 1 / (env_ao_radius * env_ao_radius);
    int ssil = env_ssil && albedo_frame == frames, gi = env_gi && albedo_frame == frames;
    if (env_ao || reflect || haze || skin || contact || ssil || gi || pshadow) ao_pass(0, z, depth, nil, &a);
    if (views && !pshadow_prepare(&a)) pshadow = 0;
    int bloom = env_bloom && (long)frames >= env_bloom_at, eye = env_exposure && (long)frames >= env_bloom_at;
    int glare = env_glare && (long)frames >= env_bloom_at;
    int rc = rc_on() && surface_frame == frames && albedo_frame == frames;
    int post = reflect || env_tonemap || env_hdr || haze || skin || bloom || eye || ssil || gi || glare || rc || lamps;
    if (post) {
        post_base = ao_texture(3, color.pixelFormat, color.width, color.height);
        BLCompute *blit = stat_compute(__func__);
        [blit copyFromTexture:color toTexture:post_base];
        [blit endEncoding];
        if (lamps) lamps_run(post_base, color, depth);
        if (rc) rc_run(color, depth, z);
    }
    // The traces side by side (post_traces): the occlusion, with the bounced light gathered
    // along the same steps; the contact shadows; the haze. None reads another's result, so
    // one compute encoder runs them with no barrier between; their filters follow.
    id<MTLTexture> raw = ao_texture(1, MTLPixelFormatR16Float, hw, hh), il = nil, il_edges = nil, picture = nil;
    if (ssil) {
        picture = ssil_picture(post_base, depth, z, albedo_texture(color), &a);
        il = ssil_texture(2, MTLPixelFormatRGBA16Float, hw, hh, 0), il_edges = ssil_texture(4, MTLPixelFormatR8Unorm, hw, hh, 0);
    }
    int fog = 0;
    if (env_ao || ssil || gi || contact || haze || pshadow) {
        if (env_ao || ssil || gi) ao_depth_copies(z, &a);
        BLCompute *traces = stat_compute("post_traces");
        // The bounced light's gather also yields an occlusion, from its turning pattern;
        // the occlusion applied is traced on its own with the still one (ao_a), so the
        // bounced light is as it was. Without the occlusion its trace writes `raw` as before.
        if (ssil) ao_occlusion(traces, env_ao ? ao_texture(21, MTLPixelFormatR16Float, hw, hh) : raw, z, &a, picture, il, il_edges);
        if (env_ao) ao_occlusion(traces, raw, z, &ao_a, nil, nil, nil);
        if (contact) contact = contact_trace(traces, color, z, &a);
        if (pshadow) pshadow_trace(traces, z);
        if (haze) fog = fog_trace(traces, z, a.full);
        [traces endEncoding];
    }
    if (env_ao) {
        id<MTLTexture> soft = ao_texture(2, MTLPixelFormatRG32Float, hw, hh);
        ao_pass(2, soft, raw, z, &ao_a);
        // Two in turn: last frame's is kept for FSR 3's reactive mask (ao_react).
        id<MTLTexture> full = ao_texture(frames & 1 ? 30 : 23, MTLPixelFormatR8Unorm, color.width, color.height);
        ao_pass(7, full, soft, depth, &ao_a);
        ao_result = full, ao_result_params = ao_a;
        ao_result_params.people = info_frame == frames ? AO_PEOPLE : 1;
        if (ao_now_frame != frames) ao_before = ao_now, ao_before_frame = ao_now_frame;
        ao_now = full, ao_now_frame = frames, ao_now_params = ao_a;
    }
    if (contact) contact_run(z, depth, &a);
    if (pshadow) pshadow_run(z, depth, &a);
    taa_fx[0] = env_ao ? ao_result : nil, taa_fx[1] = contact ? contact_result : nil;
    taa_fx[2] = pshadow ? pshadow_result : nil, taa_fx[3] = taa_fx[4] = nil;
    if (!post) return;
    BLCompute *blit;
    struct ssr_params p = {{(float)color.width, (float)color.height}, {(float)hw, (float)hh}, view_proj.p00,
                           view_proj.p11, reflect && ssr_on() ? env_ssr_strength : 0, 2000,
                           (float)env_ssr_show, env_ssr_fresnel, env_ssr_blur, (float)env_tonemap, env_tonemap_expand,
                           0, 0, 0, 0, 0, 0, 0, env_hdr ? hdr_peak() : 1};
    post_ssr = post_aux = post_fog = post_skin = post_base;  // bound but unread without them
    wet_normals = wet_amounts = wet_glints = nil;
    if (wet || (reflect && ssr_on())) p.wet = (float)wet_run(color, z, &a, wet);
    if (reflect) {
        id<MTLTexture> raw = ao_texture(4, MTLPixelFormatRGBA16Float, hw, hh);
        post_aux = ao_texture(6, SSR_AUX_FORMAT, hw, hh);
        post_ssr = ao_texture(5, MTLPixelFormatRGBA16Float, hw, hh);
        static id<MTLTexture> none;  // 1x1, all 0: no facing known
        if (!none) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:SURFACE_FORMAT width:1
                                                                                         height:1 mipmapped:NO];
            none = [mtl newTextureWithDescriptor:td];
            uint16_t zero[4] = {0};
            [none replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero bytesPerRow:sizeof zero];
        }
        ssr_surface = surface_frame == frames ? surface_texture(color) : none;
        p.frame = taa_pending ? (float)(frames % 1024) : 0;
        const struct bl_trace *rt = rtr_trace_now();
        if (rt) rtr_run(rt, raw, post_aux, z, color, &p);
        else {
            ssr_hiz_build(z);
            ssr_pass(0, raw, post_aux, z, info_texture(color), post_base, &p);
        }
        id<MTLTexture> traced = raw;
        if (taa_pending) {
            // Blended over frames before the filter: each frame's rays leave in other
            // directions of their lobes and from depth offset by the TAA jitter, so thin
            // things (the bottles on a bar) are hit on some frames and not others.
            static unsigned long last;
            static int which;
            id<MTLTexture> prev = ao_texture(17 + which, MTLPixelFormatRGBA16Float, hw, hh);
            id<MTLTexture> next = ao_texture(18 - which, MTLPixelFormatRGBA16Float, hw, hh);
            if (last == frames - 1 && !taa_reset) ssr_history_run(next, raw, prev, taa_mv, z, post_aux, &p);
            else {
                blit = stat_compute(__func__);
                [blit copyFromTexture:raw toTexture:next];
                [blit endEncoding];
            }
            traced = next, which ^= 1, last = frames;
        }
        ssr_pass(1, post_ssr, nil, traced, z, post_aux, &p);
        post_ssr = planar_apply(post_ssr, post_aux, depth, info_texture(color));  // planar test
    }
    if (fog) fog_run(z, depth, &p);
    if (skin) skin_run(color, z, hw, hh, &p);
    post_bounce = post_base;
    if (ssil) {
        post_bounce = ssil_run(il, il_edges, z, depth);
        p.ssil = env_ssil_strength, p.ssil_show = (float)env_ssil_show;
    }
    post_gi = post_base;
    if (gi) post_gi = gi_run(post_base, albedo_texture(color), z, depth), p.gi = env_gi_show ? 2 : 1, p.gi_ambient = env_gi_ambient;
    post_glow = post_base;
    if (bloom) post_glow = bloom_run(post_base), p.bloom = env_bloom_show ? 2 : env_bloom_strength;
    if (eye) exposure_run(post_base), p.exposure = env_exposure_show ? 2 : 1;
    post_glare = post_base;
    if (glare) post_glare = glare_run(post_base), p.glare = env_glare_strength;
    taa_fx[3] = reflect ? post_ssr : nil, taa_fx[4] = ssil ? post_bounce : nil;
    post_params = p, post_result = 1;
}

// Called by pass() for a new pass on the back buffer.
static void post_apply(BLRender *e, id<MTLTexture> color, int has_depth)
{
    MTLPixelFormat df = has_depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
    [e setRenderPipelineState:ssr_pipeline(2, color.pixelFormat, df)];
    static id<MTLDepthStencilState> none;
    if (!none) none = [mtl newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    [e setDepthStencilState:none];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, color.width, color.height, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, color.width, color.height}];
    [e setFragmentTexture:post_base atIndex:0];
    [e setFragmentTexture:post_params.strength > 0 || post_params.skin > 0 || post_params.wet > 0
                              ? info_texture(color)
                                                                                                  : post_base
                    atIndex:1];
    [e setFragmentTexture:post_ssr atIndex:2];
    [e setFragmentTexture:post_aux atIndex:3];
    [e setFragmentTexture:post_fog atIndex:4];
    [e setFragmentTexture:post_skin atIndex:5];
    [e setFragmentTexture:post_glow atIndex:6];
    [e setFragmentTexture:post_bounce atIndex:7];
    [e setFragmentTexture:post_params.ssil > 0 || post_params.ssil_show > 0 || post_params.gi > 0 ? albedo_texture(color)
                                                                                                   : post_base
                    atIndex:8];
    [e setFragmentTexture:post_params.wet > 0 ? wet_normals : post_base atIndex:9];
    [e setFragmentTexture:post_params.wet > 0 ? wet_amounts : post_base atIndex:10];
    [e setFragmentTexture:post_params.glare > 0 ? post_glare : post_base atIndex:11];
    [e setFragmentTexture:post_params.wet > 0 ? wet_glints : post_base atIndex:12];
    [e setFragmentTexture:post_params.gi > 0 ? post_gi : post_base atIndex:13];
    [e setFragmentBytes:&post_params length:sizeof post_params atIndex:0];
    [e setFragmentBuffer:exposure_buffer() offset:0 atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    post_result = 0;
}

// Called by pass() for a new pass on the back buffer, after post_apply.
static void ao_apply(BLRender *e, id<MTLTexture> color, int has_depth)
{
    MTLPixelFormat df = has_depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
    [e setRenderPipelineState:ao_pipeline(env_ao_show ? 4 : 3, color.pixelFormat, df)];
    static id<MTLDepthStencilState> none;
    if (!none) none = [mtl newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    [e setDepthStencilState:none];
    [e setCullMode:MTLCullModeNone];
    [e setViewport:(MTLViewport){0, 0, color.width, color.height, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, color.width, color.height}];
    [e setFragmentTexture:ao_result atIndex:0];
    [e setFragmentTexture:ao_result_params.people < 1 ? info_texture(color) : ao_result atIndex:1];
    [e setFragmentBytes:&ao_result_params length:sizeof ao_result_params atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    ao_result = nil;
}

// Before a draw to the back buffer: once the world view is drawn, the first draw of the
// view model (drawn with a narrowed depth range) or of the 2D HUD runs the effects.
static void post_before_draw(struct d3d_state *s, const struct element *el, int nel)
{
    if (view_state != 1 || s->render_target[0] != s->back_buffer) return;
    int end = u2f(s->viewport[5]) < 0.99f;
    if (!end) {
        int perspective;
        if (s->vs) {
            const uint32_t *w = s->vs_f[11];
            perspective = w[0] || w[1] || w[2] || u2f(w[3]) != 1;
        } else {
            int pretransformed = 0;
            for (int i = 0; i < nel; i++) pretransformed |= el[i].usage == 9;  // POSITIONT
            const float *p = (const float *)s->transform[3];
            perspective = !pretransformed && (p[3] != 0 || p[7] != 0 || p[11] != 0 || p[15] != 1);
        }
        end = !perspective;
    }
    if (end) post_run(s);
}

// --- draws -------------------------------------------------------------------------

static uint32_t index_count(uint32_t type, uint32_t prims)
{
    switch (type) {
    case 1: return prims;          // POINTLIST
    case 2: return 2 * prims;      // LINELIST
    case 3: return prims + 1;      // LINESTRIP
    case 4: return 3 * prims;      // TRIANGLELIST
    case 5: return prims + 2;      // TRIANGLESTRIP
    case 6: return 3 * prims;      // TRIANGLEFAN, drawn as a list
    default: return 0;
    }
}

static MTLPrimitiveType primitive(uint32_t type)
{
    switch (type) {
    case 1: return MTLPrimitiveTypePoint;
    case 2: return MTLPrimitiveTypeLine;
    case 3: return MTLPrimitiveTypeLineStrip;
    case 5: return MTLPrimitiveTypeTriangleStrip;
    default: return MTLPrimitiveTypeTriangle;
    }
}

// Where a stream's vertices come from for this draw.
struct stream_src { id<MTLBuffer> buf; NSUInteger offset; uint32_t stride; };

// A stream's data for vertices [first, first + count): a static buffer in place, or a
// copy of the range from a dynamic one. The offset is that of vertex 0 for static
// buffers and of vertex `first` for copies (*rebased set).
static struct stream_src stream_data(struct obj *vb, uint32_t offset, uint32_t stride, uint32_t first, uint32_t count,
                                     int *rebased)
{
    struct stream_src r = {nil, 0, stride};
    if (!vb) return r;
    // A static buffer rewritten after draws used it must not change under those draws:
    // they may still be encoded in this frame or running on the GPU (the window keeps
    // up to FRAMES_IN_FLIGHT frames queued). Each rewrite gets a new MTLBuffer, and a
    // buffer rewritten often is copied per draw from then on, like D3DUSAGE_DYNAMIC ones.
    if (vb->dirty && vb->gpu && !(vb->usage & 0x200) && vb->rewrites < 8) {
        CFRelease(vb->gpu);
        vb->gpu = NULL;
        vb->rewrites++;
    }
    int dynamic = (vb->usage & 0x200) != 0 || vb->rewrites >= 8;  // D3DUSAGE_DYNAMIC
    if (!dynamic) {
        id<MTLBuffer> b = (__bridge id<MTLBuffer>)vb->gpu;
        if (!b) {
            b = [mtl newBufferWithBytes:bl_g2h(vb->mem) length:vb->size ? vb->size : 4
                                options:MTLResourceStorageModeShared];
            vb->gpu = (__bridge_retained void *)b;
            vb->dirty = 0;
        }
        r.buf = b, r.offset = offset;
        *rebased = 0;
        return r;
    }
    uint64_t start = (uint64_t)offset + (uint64_t)first * stride, len = (uint64_t)count * stride;
    if (start > vb->size) start = vb->size, len = 0;
    if (start + len > vb->size) len = vb->size - start;
    r.buf = upload((const uint8_t *)bl_g2h(vb->mem) + start, len ? len : 4, &r.offset);
    *rebased = 1;
    return r;
}

// Whether n is in a comma-separated list of numbers.
static int listed(const char *list, unsigned long n)
{
    for (const char *p = list; p; p = strchr(p, ','), p = p ? p + 1 : NULL)
        if (strtoul(p, NULL, 10) == n) return 1;
    return 0;
}

static void log_draw(struct d3d_state *s, const char *what, uint32_t type, uint32_t count)
{
    if (!draw_stats || (long)frames < draw_stats_frame || (long)frames >= draw_stats_frame + draw_stats_count) return;
    struct obj *t = s->texture[0];
    fprintf(stderr, "[%s] #%lu type %u prims %u vs %d ps %d fvf 0x%x rt %ux%u vp %u,%u %ux%u z %g-%g tex0 %ux%u fmt %u blend %u z %u/%u\n",
            what, draws, type, count, s->vs != NULL, s->ps != NULL, s->fvf,
            s->render_target[0] ? s->render_target[0]->width : 0, s->render_target[0] ? s->render_target[0]->height : 0,
            s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3], u2f(s->viewport[4]), u2f(s->viewport[5]),
            t ? t->width : 0, t ? t->height : 0, t ? t->format : 0, s->rs[27], s->rs[7], s->rs[14]);
}

// Everything a draw needs except vertex and index data; returns 0 if it cannot draw.
// Characters' detail normal maps (BL_DETAIL=0 off; BL_DETAIL_STRENGTH, default 1; the
// shine they and their roughness maps give skin and cloth, BL_SHINE, default 4; light
// with a direction across them, BL_CHARLIGHT, 0 to 1, default 1, darkening the side away
// from the lights to no less than BL_CHARLIGHT_MIN of the game's light, default 0.8): the map
// for the draw setup_draw is on, bound at [[texture(15)]] with the camera and the map's
// lights at [[buffer(3)]] (d3d9_shader.c ps_detail).
static id<MTLTexture> detail_map, detail_color;  // detail_color: the upscaled colour texture, or nil
static int detail_face;  // detail_map is a face's or a head's (bl_detail_is_face): the skin detail
static id<MTLTexture> detail_mask;  // where a body's skin is, or a face's pores (bl_detail_skin_mask), or nil
static int view_lights(void);
// Hair redrawn as strips (hair_swap_for).
struct hair_swap {
    id<MTLBuffer> vb, ib;  // vb nil: the game's vertices, ib its triangles to keep
    uint32_t nidx;
    id<MTLTexture> tex;
    id<MTLBuffer> base_ib;  // with strips: the game's triangles drawn under them (nil: all)
    uint32_t nbase_idx;
    id<MTLTexture> base_tex;  // and their colour texture, matched to the strips (nil: the game's)
    id<MTLBuffer> strand;     // strands: each point's colour and half-width (world units); nil: strips
    uint32_t npts;            // strands: the points (vb's vertices); ib holds their segments, two each
    id<MTLBuffer> cap, col;   // strands: their points captured each frame (hair_capture)
    id<MTLBuffer> base_vb;    // strands: the game's vertices for the base, pulled in under them
    id<MTLBuffer> own_ib;     // strands: the game's triangles drawn as the game draws them (her fringe)
    uint32_t nown_idx;
    // Their sway (hair_sim.inc hs_sway): the game's vertices copied (drawn from 0); the sway
    // variant's [[buffer(24)]] (the swing's clip-space step, then each vertex's share of it,
    // none at the roots); the spring's state.
    id<MTLBuffer> own_vb, sway_buf, sway_st;
    // Strands, for their physics (hair_sim.inc): the points in the model's space, the scalp's
    // triangle centres (nscalp) in it, the simulation once made.
    float *rest, *scalp;
    uint32_t nscalp;
    struct hsim *sim;
    int sim_failed;
};
static struct hair_swap *hair_swap;  // the draw's, while d3d_render_draw draws it
// The lightmap page the draw reads smoothly (lightmap_for), and the samplers (bit n) reading it.
static struct lightmap_page *lightmap_draw;
static uint32_t lightmap_stages;
static id<MTLTexture> lightmap_rects(struct lightmap_page *p);
// The lighting rebake (lightmap_rebake...): whether the page has rebaked surfaces to show,
// its rectangles with them marked, and the rebaked page.
static int lightmap_rebaked(struct lightmap_page *p);
static id<MTLTexture> lightmap_rebake_rects(struct lightmap_page *p);
static id<MTLTexture> lightmap_rebake_page(struct lightmap_page *p, int old);

// Hair's two passes (solid, then the blended see-through rest), except for strips: their
// blended pass, drawn in no order across thousands of layered cards, shows the dark
// behind them as specks. Alpha to coverage alone gives their edges.
static int hair_soft_on(void) { return env_hair_soft > 0 && !(hair_swap && hair_swap->vb); }
// Character textures drawn exactly as the game draws them, by name (assets/drawn_as_game.txt).
static int drawn_as_game(const char *name)
{
    static NSArray<NSString *> *names;
    if (!names) {
        char exe[PATH_MAX];
        uint32_t size = sizeof exe;
        if (_NSGetExecutablePath(exe, &size)) exe[0] = 0;
        NSString *path = [[@(exe) stringByAppendingPathComponent:@"../../../assets/drawn_as_game.txt"] stringByStandardizingPath];
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!text) bl_fatal("%s is missing (it comes with the source)", path.UTF8String);
        NSMutableArray<NSString *> *list = [NSMutableArray new];
        for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet])
            if (line.length && ![line hasPrefix:@"#"]) [list addObject:line];
        names = list;
    }
    size_t n = name ? strlen(name) : 0;
    for (NSString *s in names) {
        size_t m = strlen(s.UTF8String);
        if (n >= m && !strcasecmp(name + n - m, s.UTF8String)) return 1;
    }
    return 0;
}
static void detail_bind(BLRender *e)
{
    // 0: depth and projection; 1: 1 / target size, bump strength, light count; 2 and 3:
    // the shine, hair and light settings; 4: the skin detail's strength (0: none), its
    // the texture's size and whether there is a skin mask (texture 18); 5: the cloth weave's
    // strength (0: none), the largest pore and thread spacing in world units; 6: texels per
    // pore and per thread; then four per light (struct fog_light: position
    // and range, colour and spot's inner cosine, spot direction and outer cosine, falloff).
    // All of char_lights: each pixel takes what reaches it, lights past a character add
    // nothing there.
    float dl[7 + 4 * CHAR_LIGHTS][4] = {{view_proj.alpha, view_proj.beta, view_proj.p00, view_proj.p11}};
    id<MTLTexture> rt = enc_color ? target_texture(enc_color) : nil;
    int n = env_sss_sheen >= 0 && view_lights() ? frame_nchar : 0;
    dl[1][0] = rt ? 1.0f / (float)rt.width : 0, dl[1][1] = rt ? 1.0f / (float)rt.height : 0;
    dl[1][2] = env_detail_strength, dl[1][3] = (float)n;
    for (int i = 0; i < n; i++) memcpy(dl[7 + 4 * i], &char_lights[i], sizeof char_lights[i]);
    if ((detail_face || detail_mask) && env_skin_detail && env_skin_detail_size > 0)
        dl[4][0] = fminf(fmaxf(env_skin_detail_strength * (detail_mask && !detail_face ? env_skin_detail_body : 1), 0), 2);
    dl[4][1] = (float)detail_map.width, dl[4][2] = (float)detail_map.height;
    dl[4][3] = detail_mask ? (detail_face ? 2 : 1) : 0;
    if (detail_mask && !detail_face && env_cloth_detail && env_cloth_detail_size > 0)
        dl[5][0] = fminf(fmaxf(env_cloth_detail_strength, 0), 2);
    dl[5][1] = fmaxf(detail_mask && !detail_face ? env_skin_detail_max_body : env_skin_detail_max, 1e-3f);
    dl[5][2] = fmaxf(env_cloth_detail_max, 1e-3f);
    dl[6][0] = fmaxf(env_skin_detail_size, 0.5f), dl[6][1] = fmaxf(env_cloth_detail_size, 0.5f);
    dl[2][0] = env_shine, dl[2][1] = env_charlight, dl[2][2] = env_hair_u;
    // Strips made for the hair lie closer to the head than the game's hair (the fringe on
    // the forehead) and are soft already: a shorter fade, or they would fade away.
    dl[2][3] = hair_swap && hair_swap->vb ? 0.15f * env_hair_fade : env_hair_fade;
    // Strips made for the hair draw their strands in their own texture: no pattern on top.
    dl[3][0] = hair_swap && hair_swap->vb ? 0.0f : env_hair_strands;
    dl[3][1] = env_charlight_min, dl[3][2] = env_hair_root, dl[3][3] = env_hair_glow;
    // Over setFragmentBytes' 4 KB with many lights.
    NSUInteger off;
    id<MTLBuffer> b = upload(dl, sizeof dl[0] * (NSUInteger)(7 + 4 * n), &off);
    [e setFragmentBuffer:b offset:off atIndex:3];
    [e setFragmentTexture:detail_map atIndex:15];
    [e setFragmentTexture:detail_mask ? detail_mask : detail_map atIndex:18];  // read only with a mask
}
// Hair's soft edge needs the depth of what was drawn before the hair, which a pass cannot
// read of its own depth: before a character's first hair draw (alpha-tested, skinned,
// with no normal map of its own), the pass ends and its depth is copied.
static id<MTLTexture> hair_depth;
static unsigned long hair_depth_frame = ~0ul;
static int hair_others;  // draws other than hair since the copy
static void hair_before_draw(struct d3d_state *s)
{
    if (env_hair_fade <= 0 || !env_sss || env_detail <= 0 || !s->vs || !s->depth_stencil ||
        s->render_target[0] != s->back_buffer || menu_frame || view_state == 2)
        return;
    BLShader *vs = shader_of(s->vs);
    int skinned = 0;
    for (int i = 0; i < 16; i++)
        if ((vs->info.input_mask & (1u << i)) && (vs->info.input_usage[i] == 1 || vs->info.input_usage[i] == 2))
            skinned = 1;
    struct obj *t0 = s->texture[0];
    int hair = skinned && s->rs[15] && !s->rs[27] && t0 && t0->type == OBJ_TEXTURE && t0->subs[0] && t0->subs[0]->mem;
    if (hair) {
        id<MTLTexture> color = nil;
        hair = !detail_normal_timed(mtl, t0->serial, 0, t0->fills, t0->width, t0->height, t0->format, bl_g2h(t0->subs[0]->mem),
                                 t0->subs[0]->pitch, &color);
    }
    if (!hair) {
        hair_others = 1;
        return;
    }
    if (hair_depth_frame == frames && !hair_others) return;
    end_pass();
    struct obj *depth = s->depth_stencil;
    id<MTLTexture> src = target_texture(depth);
    if (!hair_depth || hair_depth.width != src.width || hair_depth.height != src.height ||
        hair_depth.pixelFormat != src.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                     width:src.width
                                                                                    height:src.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        hair_depth = [mtl newTextureWithDescriptor:td];
        hair_depth.label = @"depth before hair";
    }
    BLCompute *blit = stat_compute(__func__);
    [blit copyFromTexture:src toTexture:hair_depth];
    [blit endEncoding];
    hair_depth_frame = frames, hair_others = 0;
}

// Hair strands drawn by the renderer itself (tex_detail.h bl_hair_mesh strand), after
// Scthe's frostbitten-hair-webgpu (MIT): no triangles, each strand a line of its true
// width, the share of each pixel it covers worked out exactly and the strands blended
// front to back, so thin hair stays smooth instead of breaking into blocks.
// The game draws the strand points (setup_draw, variant strand), which captures each
// point's clip position and smooth normal and its colour as the game lights it
// (hair_capture). After the world view (post_run), hair_run: each segment to the screen,
// shone with the character lights (Kajiya-Kay, as ps_detail shines hair) and counted into
// the 8x8 tiles it crosses, leaving out tiles where it lies behind everything drawn (hidden
// hair costs nothing); the counts summed to each tile's start in one list; the segments
// written into it; then a group a tile, each thread a pixel, the tile's segments read in
// batches of 64: the nearest 8 kept by depth, the rest blended behind them, each
// faded where it meets what is drawn (the head) and darker at its roots. The result is
// laid over the world view, its pixels marked as not skin for the passes after.
static const char *const hair_source =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct HP {\n"
    "    float4 vp;    // the viewport: x, y, width, height in pixels\n"
    "    float4 proj;  // depth alpha, beta (depth = alpha + beta / w), p00, p11\n"
    "    float4 look;  // shine, glow from behind, root darkening, soft edge (world units)\n"
    "    uint nseg, npts, nlights, ntiles; uint tiles_x, tiles_y, cap, pad;\n"
    "};\n"
    "struct FL { float4 pos, color, dir, att; };\n"
    // A segment on the screen: its ends in pixels, their w and half-widths in pixels
    // (0: not drawn), their colours.
    "struct Seg { float4 ab; float4 wh; float4 ca, cb; };\n"
    "static float2 hair_px(constant HP &h, float4 p) {\n"
    "    return h.vp.xy + float2(p.x / p.w * 0.5 + 0.5, 0.5 - p.y / p.w * 0.5) * h.vp.zw;\n"
    "}\n"
    // Whether a segment (ends a, b, reach r) comes near a tile (8x8 pixels).
    "static bool hair_tile_hit(float2 a, float2 b, float r, uint tx, uint ty) {\n"
    "    float2 c = float2(tx, ty) * 8.0 + 4.0, d = b - a;\n"
    "    float t = dot(d, d) > 1e-8 ? saturate(dot(c - a, d) / dot(d, d)) : 0.0;\n"
    "    return length(c - (a + t * d)) <= r + 5.66;\n"
    "}\n"
    "static float3 hair_shine(constant HP &h, constant FL *L, float3 c, float3 alb, float3 P, float3 N, float3 T) {\n"
    "    float3 V = -normalize(P);\n"
    "    float E = 0.0, S = 0.0, Sh = 0.0, Tr = 0.0, Et = 0.0;\n"
    "    for (uint k = 0; k < h.nlights; k++) {\n"
    "        FL l = L[k];\n"
    "        float3 v = l.pos.xyz - P;\n"
    "        float d2 = max(dot(v, v), 64.0), dd = sqrt(d2);\n"
    "        float3 Ld = v / dd;\n"
    "        float e = dot(l.color.xyz, float3(0.2126, 0.7152, 0.0722)) / (l.att.x + l.att.y * dd + l.att.z * d2);\n"
    "        if (l.pos.w > 0.0) { float x = dd / l.pos.w; e *= saturate(1.0 - x * x * x * x); }\n"
    "        if (dot(l.dir.xyz, l.dir.xyz) > 0.25) {\n"
    "            float cs = dot(-Ld, l.dir.xyz);\n"
    "            e *= cs <= l.dir.w ? 0.0 : saturate((cs - l.dir.w) / max(l.color.w - l.dir.w, 1e-4));\n"
    "        }\n"
    "        if (e <= 0.0) continue;\n"
    "        E += e * (dot(N, Ld) * 0.5 + 0.5), Et += e;\n"
    // Two lobes: a white one shifted towards the tips, a wider one in the hair's colour
    // towards the roots; and light from behind, through the strands.
    "        float3 H = normalize(Ld + V);\n"
    "        float3 t1 = normalize(T - 0.08 * N), t2 = normalize(T + 0.12 * N);\n"
    "        float h1 = dot(t1, H), h2 = dot(t2, H);\n"
    "        float w = smoothstep(-0.3, 0.3, dot(N, Ld));\n"
    "        S += e * w * pow(sqrt(saturate(1.0 - h1 * h1)), 90.0);\n"
    "        Sh += e * w * pow(sqrt(saturate(1.0 - h2 * h2)), 22.0);\n"
    "        Tr += e * pow(saturate(dot(Ld, -V)), 4.0);\n"
    "    }\n"
    "    if (E <= 1e-6) return c;\n"
    "    float3 lt = c / max(alb, float3(0.02));\n"  // the game's light here
    "    float3 sh = lt * (h.look.x / E) * (0.15 * S + 0.18 * Sh * alb) + lt * alb * (0.6 * h.look.y * Tr / max(Et, 1e-6));\n"
    "    return c + min(sh, float3(1.0));\n"
    "}\n"
    "kernel void hair_clear(constant HP &h [[buffer(0)]], device uint *count [[buffer(7)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i < h.ntiles) count[i] = 0;\n"
    "}\n"
    // Each tile's farthest drawn depth (as w; 1e30 where nothing is drawn), worked out as
    // hair_fine works out each pixel's: a segment at or behind it everywhere covers none of
    // the tile's pixels, so it is left out of the tile's list.
    "kernel void hair_tiledepth(constant HP &h [[buffer(0)]], depth2d<float, access::read> dt [[texture(0)]],\n"
    "                           texture2d<half, access::write> out [[texture(1)]], device float *tfar [[buffer(11)]],\n"
    "                           uint2 tg [[threadgroup_position_in_grid]], uint2 lt [[thread_position_in_threadgroup]],\n"
    "                           uint li [[thread_index_in_threadgroup]], uint si [[simdgroup_index_in_threadgroup]],\n"
    "                           uint sl [[thread_index_in_simdgroup]]) {\n"
    "    threadgroup float part[2];\n"
    "    uint2 px = tg * 8 + lt;\n"
    "    float ws = 0.0;\n"
    "    if (px.x < out.get_width() && px.y < out.get_height()) {\n"
    "        ws = 1e30; float wb = h.proj.y / min(dt.read(px) - h.proj.x, -1e-7); if (wb > 0.0) ws = wb;\n"
    "    }\n"
    "    ws = simd_max(ws);\n"
    "    if (sl == 0) part[si] = ws;\n"
    "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "    if (li == 0) tfar[tg.y * h.tiles_x + tg.x] = max(part[0], part[1]);\n"
    "}\n"
    "kernel void hair_seg(constant HP &h [[buffer(0)]], device const uint *idx [[buffer(1)]],\n"
    "                     device const float4 *cap [[buffer(2)]], device const float4 *col [[buffer(3)]],\n"
    "                     device const float4 *st [[buffer(4)]], constant FL *L [[buffer(5)]],\n"
    "                     device Seg *seg [[buffer(6)]], device atomic_uint *count [[buffer(7)]],\n"
    "                     device const float *tfar [[buffer(11)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= h.nseg) return;\n"
    "    uint ia = idx[2 * i], ib = idx[2 * i + 1];\n"
    "    float4 pa = cap[2 * ia], pb = cap[2 * ib];\n"
    "    Seg s;\n"
    "    s.ab = 0, s.wh = 0, s.ca = 0, s.cb = 0;\n"
    "    if (pa.w < 0.5 || pb.w < 0.5 || ia >= h.npts || ib >= h.npts) { seg[i] = s; return; }\n"
    "    float2 a = hair_px(h, pa), b = hair_px(h, pb);\n"
    "    float ha = st[ia].w * h.proj.z * 0.5 * h.vp.z / pa.w, hb = st[ib].w * h.proj.z * 0.5 * h.vp.z / pb.w;\n"
    "    float r = max(ha, hb) + 1.0;\n"
    "    float2 lo = min(a, b) - r, hi = max(a, b) + r;\n"
    "    if (hi.x < 0.0 || hi.y < 0.0 || lo.x >= float(h.tiles_x * 8) || lo.y >= float(h.tiles_y * 8)) { seg[i] = s; return; }\n"
    // Points the game drew off screen keep an old colour, or none: the other end's.
    "    float4 ca = col[ia], cb = col[ib];\n"
    "    if (ca.w <= 0.0) ca = cb;\n"
    "    if (cb.w <= 0.0) cb = ca;\n"
    "    if (ca.w <= 0.0) ca = cb = float4(st[ia].xyz * 0.3, 1.0);\n"
    "    float3 Pa = float3(pa.x / h.proj.z, pa.y / h.proj.w, pa.w), Pb = float3(pb.x / h.proj.z, pb.y / h.proj.w, pb.w);\n"
    "    float4 na = cap[2 * ia + 1], nb = cap[2 * ib + 1];\n"
    "    float3 Na = float3(na.x / h.proj.z, na.y / h.proj.w, na.w), Nb = float3(nb.x / h.proj.z, nb.y / h.proj.w, nb.w);\n"
    "    Na = dot(Na, Na) > 1e-12 ? normalize(Na) : float3(0.0, 0.0, -1.0);\n"
    "    Nb = dot(Nb, Nb) > 1e-12 ? normalize(Nb) : Na;\n"
    "    float3 T = Pb - Pa;\n"
    "    T = dot(T, T) > 1e-12 ? normalize(T) : float3(0.0, 1.0, 0.0);\n"
    "    s.ab = float4(a, b), s.wh = float4(pa.w, pb.w, ha, hb);\n"
    "    s.ca = float4(hair_shine(h, L, ca.rgb, st[ia].xyz, Pa, Na, T), 1.0);\n"
    "    s.cb = float4(hair_shine(h, L, cb.rgb, st[ib].xyz, Pb, Nb, T), 1.0);\n"
    "    seg[i] = s;\n"
    "    int2 t0 = max(int2(floor(lo / 8.0)), int2(0)), t1 = min(int2(floor(hi / 8.0)), int2(h.tiles_x, h.tiles_y) - 1);\n"
    "    float wn = min(s.wh.x, s.wh.y);\n"
    "    for (int ty = t0.y; ty <= t1.y; ty++)\n"
    "        for (int tx = t0.x; tx <= t1.x; tx++) {\n"
    "            uint k = uint(ty) * h.tiles_x + uint(tx);\n"
    "            if (wn < tfar[k] && hair_tile_hit(a, b, r, uint(tx), uint(ty)))\n"
    "                atomic_fetch_add_explicit(&count[k], 1u, memory_order_relaxed);\n"
    "        }\n"
    "}\n"
    // The counts summed into each tile's start in the list (one group of 1024).
    "kernel void hair_scan(constant HP &h [[buffer(0)]], device const uint *count [[buffer(7)]],\n"
    "                      device uint *offs [[buffer(8)]], device uint *cursor [[buffer(9)]],\n"
    "                      uint t [[thread_position_in_threadgroup]]) {\n"
    "    threadgroup uint part[1024];\n"
    "    uint per = (h.ntiles + 1023) / 1024, b0 = t * per, b1 = min(b0 + per, h.ntiles), sum = 0;\n"
    "    for (uint i = b0; i < b1; i++) sum += count[i];\n"
    "    part[t] = sum;\n"
    "    for (uint k = 1; k < 1024; k *= 2) {\n"
    "        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "        uint v = t >= k ? part[t - k] : 0;\n"
    "        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "        part[t] += v;\n"
    "    }\n"
    "    uint at = part[t] - sum;\n"
    "    for (uint i = b0; i < b1; i++) offs[i] = cursor[i] = at, at += count[i];\n"
    "}\n"
    "kernel void hair_scatter(constant HP &h [[buffer(0)]], device const Seg *seg [[buffer(6)]],\n"
    "                         device atomic_uint *cursor [[buffer(9)]], device uint *list [[buffer(10)]],\n"
    "                         device const float *tfar [[buffer(11)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= h.nseg) return;\n"
    "    Seg s = seg[i];\n"
    "    if (s.wh.x <= 0.0) return;\n"
    "    float2 a = s.ab.xy, b = s.ab.zw;\n"
    "    float r = max(s.wh.z, s.wh.w) + 1.0;\n"
    "    float2 lo = min(a, b) - r, hi = max(a, b) + r;\n"
    "    int2 t0 = max(int2(floor(lo / 8.0)), int2(0)), t1 = min(int2(floor(hi / 8.0)), int2(h.tiles_x, h.tiles_y) - 1);\n"
    "    float wn = min(s.wh.x, s.wh.y);\n"
    "    for (int ty = t0.y; ty <= t1.y; ty++)\n"
    "        for (int tx = t0.x; tx <= t1.x; tx++) {\n"
    "            uint t = uint(ty) * h.tiles_x + uint(tx);\n"
    "            if (wn < tfar[t] && hair_tile_hit(a, b, r, uint(tx), uint(ty))) {\n"
    "                uint k = atomic_fetch_add_explicit(&cursor[t], 1u, memory_order_relaxed);\n"
    "                if (k < h.cap) list[k] = i;\n"
    "            }\n"
    "        }\n"
    "}\n"
    // A pixel: its coverage by each segment of the tile (the strand's width across the pixel,
    // and along it a half pixel past each end, so two segments meeting share the pixel
    // there), the nearest 8 kept in order, the rest blended behind as one.
    "kernel void hair_fine(constant HP &h [[buffer(0)]], device const Seg *seg [[buffer(6)]],\n"
    "                      device const uint *count [[buffer(7)]], device const uint *offs [[buffer(8)]],\n"
    "                      device const uint *list [[buffer(10)]], depth2d<float, access::read> dt [[texture(0)]],\n"
    "                      texture2d<half, access::write> out [[texture(1)]],\n"
    "                      uint2 tg [[threadgroup_position_in_grid]], uint2 lt [[thread_position_in_threadgroup]],\n"
    "                      uint li [[thread_index_in_threadgroup]]) {\n"
    "    threadgroup Seg sh[64];\n"
    "    uint t = tg.y * h.tiles_x + tg.x, o = offs[t], n = o >= h.cap ? 0u : min(count[t], h.cap - o);\n"
    "    uint2 px = tg * 8 + lt;\n"
    "    bool inside = px.x < out.get_width() && px.y < out.get_height();\n"
    "    float ws = 1e30;\n"
    "    if (inside) { float wb = h.proj.y / min(dt.read(px) - h.proj.x, -1e-7); if (wb > 0.0) ws = wb; }\n"
    "    float2 p = float2(px) + 0.5;\n"
    "    float kd[8]; float4 kc[8]; int kn = 0;\n"
    "    float3 tc = 0.0; float tw = 0.0, tt = 1.0;\n"
    "    for (uint base = 0; base < n; base += 64) {\n"
    "        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "        if (base + li < n) sh[li] = seg[list[o + base + li]];\n"
    "        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "        uint m = min(64u, n - base);\n"
    "        for (uint j = 0; inside && j < m; j++) {\n"
    "            float4 ab = sh[j].ab, wh = sh[j].wh;\n"
    "            float2 a = ab.xy, d = ab.zw - a;\n"
    "            float l2 = dot(d, d), len = sqrt(l2);\n"
    "            float u = l2 > 1e-8 ? dot(p - a, d) / l2 : 0.5, uc = saturate(u);\n"
    "            float hw = mix(wh.z, wh.w, uc);\n"
    "            float dist = l2 > 1e-8 ? abs(d.x * (p.y - a.y) - d.y * (p.x - a.x)) / len : length(p - a);\n"
    "            float cov = min(2.0 * hw, 1.0) * saturate(max(hw, 0.5) + 0.5 - dist);\n"
    "            if (cov <= 0.0) continue;\n"
    "            cov *= l2 > 1e-8 ? saturate(u * len + 0.5) * saturate((1.0 - u) * len + 0.5) : 1.0;\n"
    "            float w = mix(wh.x, wh.y, uc);\n"
    "            cov *= saturate((ws - w) / h.look.w);\n"
    "            if (cov < 0.004) continue;\n"
    "            float4 c = mix(sh[j].ca, sh[j].cb, uc);\n"
    "            c.rgb *= mix(1.0 - 0.45 * h.look.z, 1.0, saturate((ws - w) / 0.15));\n"
    "            float4 f = float4(c.rgb * cov, cov);\n"
    "            if (kn == 8 && w >= kd[7]) { tc += f.rgb, tw += f.a, tt *= 1.0 - f.a; continue; }\n"
    "            if (kn == 8) { tc += kc[7].rgb, tw += kc[7].a, tt *= 1.0 - kc[7].a; kn = 7; }\n"
    "            int q = kn++;\n"
    "            for (; q > 0 && kd[q - 1] > w; q--) kd[q] = kd[q - 1], kc[q] = kc[q - 1];\n"
    "            kd[q] = w, kc[q] = f;\n"
    "        }\n"
    "    }\n"
    "    if (!inside) return;\n"
    "    float3 C = 0.0; float T = 1.0;\n"
    "    for (int q = 0; q < kn; q++) C += T * kc[q].rgb, T *= 1.0 - kc[q].a;\n"
    "    if (tw > 0.0) { float ta = 1.0 - tt; C += T * tc / tw * ta, T *= 1.0 - ta; }\n"
    "    out.write(half4(half3(C), half(1.0 - T)), px);\n"
    "}\n"
    "struct HV { float4 pos [[position]]; };\n"
    "vertex HV hair_vs(uint i [[vertex_id]]) {\n"
    "    HV o; o.pos = float4(float(i & 1) * 4.0 - 1.0, float(i >> 1) * 4.0 - 1.0, 0.0, 1.0); return o;\n"
    "}\n"
    "fragment float4 hair_comp(HV in [[stage_in]], texture2d<float> hc [[texture(0)]]) {\n"
    "    return hc.read(uint2(in.pos.xy));\n"
    "}\n"
    // Mostly hair: not skin, for the skin and eye passes (as a skinned character's other parts).
    "struct HM { float4 c1 [[color(1)]]; };\n"
    "fragment HM hair_mark(HV in [[stage_in]], texture2d<float> hc [[texture(0)]]) {\n"
    "    if (hc.read(uint2(in.pos.xy)).w < 0.5) discard_fragment();\n"
    "    HM o; o.c1 = float4(0.0, 0.0, 0.0, -2.0); return o;\n"
    "}\n";

struct hair_params {
    float vp[4], proj[4], look[4];
    uint32_t nseg, npts, nlights, ntiles, tiles_x, tiles_y, cap, pad;
};
#define HAIR_LIST (4u << 20)  // segment-tile pairs a frame at most
#define HAIR_CAPS 4           // strand draws a frame
// A strand draw captured this frame (hair_capture) for hair_run.
struct hair_cap {
    id<MTLBuffer> ib, strand, cap, col;
    uint32_t nseg, npts;
    struct hair_params hp;
    struct fog_light lights[CHAR_LIGHTS];
    // For the physics (hair_sim.inc): the swap, the draw's half pixel and TAA offset (its
    // inv_viewport, added after the projection as the strand shader writes `cap`), and the
    // world-to-clip rows with them and their inverse (hsim_run, from the frame's camera).
    struct hair_swap *hs;
    float sim_iv[2];
    float sim_fwd[4][4], sim_inv[4][4];
};
static struct hair_cap hair_caps[HAIR_CAPS];
static int hair_ncaps;
static unsigned long hair_caps_frame = ~0ul;

static id<MTLLibrary> hair_library(void)
{
    static id<MTLLibrary> lib;
    if (!lib) {
        NSError *error = nil;
        lib = [mtl newLibraryWithSource:@(hair_source) options:nil error:&error];
        if (!lib) bl_fatal("hair shader: %s", error.localizedDescription.UTF8String);
    }
    return lib;
}

// Called by setup_draw for a strand draw: binds where its points go and notes the view.
static void hair_capture(struct d3d_state *s, BLRender *e, float vsx, float vsy, const struct d3d_vs_params *vsp)
{
    struct hair_swap *hs = hair_swap;
    if (!hs->cap) {
        hs->cap = [mtl newBufferWithLength:(NSUInteger)hs->npts * 32 options:MTLResourceStorageModePrivate];
        hs->col = [mtl newBufferWithLength:(NSUInteger)hs->npts * 16 options:MTLResourceStorageModeShared];
        memset(hs->col.contents, 0, hs->col.length);
    }
    [e setVertexBuffer:hs->cap offset:0 atIndex:24];
    [e setFragmentBuffer:hs->col offset:0 atIndex:5];
    if (hair_caps_frame != frames) hair_ncaps = 0, hair_caps_frame = frames;
    int i = 0;
    while (i < hair_ncaps && hair_caps[i].cap != hs->cap) i++;
    if (i == HAIR_CAPS) return;
    if (i == hair_ncaps) hair_ncaps++;
    struct hair_cap *c = &hair_caps[i];
    c->ib = hs->ib, c->strand = hs->strand, c->cap = hs->cap, c->col = hs->col;
    c->nseg = hs->nidx / 2, c->npts = hs->npts;
    const uint32_t *vp = s->viewport;
    double vx = vp[0] * vsx, vw = vp[2] * vsx;
    int n = env_sss_sheen >= 0 && view_lights() ? frame_nchar : 0;
    c->hp = (struct hair_params){{(float)vx, vp[1] * vsy, (float)vw, vp[3] * vsy},
                                 {view_proj.alpha, view_proj.beta, view_proj.p00, view_proj.p11},
                                 {env_shine, env_hair_glow, env_hair_root, fmaxf(0.05f * env_hair_fade, 0.02f)},
                                 c->nseg, c->npts, (uint32_t)n};
    memcpy(c->lights, char_lights, sizeof char_lights[0] * (size_t)n);
    c->hs = hs, c->sim_iv[0] = vsp->inv_viewport[0], c->sim_iv[1] = vsp->inv_viewport[1];
}

#include "hair_sim.inc"

// After the world view (post_run): the strands captured this frame, drawn over it.
static void hair_run(id<MTLTexture> color, id<MTLTexture> depth)
{
    if (hair_caps_frame != frames || !hair_ncaps) return;
    hair_caps_frame = ~0ul;
    static id<MTLBuffer> seg, count, offs, cursor, list, tfar;
    static id<MTLTexture> out;
    static id<MTLComputePipelineState> kclear, kdepth, kseg, kscan, kscatter, kfine;
    uint32_t tx = (uint32_t)(color.width + 7) / 8, ty = (uint32_t)(color.height + 7) / 8, nt = tx * ty;
    if (!count || count.length < nt * 4) {
        count = [mtl newBufferWithLength:nt * 4 options:MTLResourceStorageModePrivate];
        tfar = [mtl newBufferWithLength:nt * 4 options:MTLResourceStorageModePrivate];
        offs = [mtl newBufferWithLength:nt * 4 options:MTLResourceStorageModePrivate];
        cursor = [mtl newBufferWithLength:nt * 4 options:MTLResourceStorageModePrivate];
    }
    if (!list) list = [mtl newBufferWithLength:HAIR_LIST * 4 options:MTLResourceStorageModePrivate];
    if (!out || out.width != color.width || out.height != color.height) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                     width:color.width
                                                                                    height:color.height
                                                                                 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        out = [mtl newTextureWithDescriptor:td];
        out.label = @"hair strands";
    }
    int info = info_frame == frames;
    static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *pipes;
    if (!pipes) pipes = [NSMutableDictionary new];
    id<MTLRenderPipelineState> comp[2];
    for (int k = 0; k < 1 + info; k++) {
        NSString *key = [NSString stringWithFormat:@"%d/%d/%lu", k, info, (unsigned long)color.pixelFormat];
        if (!pipes[key]) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [hair_library() newFunctionWithName:@"hair_vs"];
            d.fragmentFunction = [hair_library() newFunctionWithName:k ? @"hair_mark" : @"hair_comp"];
            d.colorAttachments[0].pixelFormat = color.pixelFormat;
            if (info) d.colorAttachments[1].pixelFormat = INFO_FORMAT;
            if (k) d.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
            else {
                d.colorAttachments[0].blendingEnabled = YES;
                d.colorAttachments[0].sourceRGBBlendFactor = d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                d.colorAttachments[0].destinationRGBBlendFactor = d.colorAttachments[0].destinationAlphaBlendFactor =
                    MTLBlendFactorOneMinusSourceAlpha;
                if (info) d.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            }
            NSError *error = nil;
            id<MTLRenderPipelineState> p = [mtl newRenderPipelineStateWithDescriptor:d error:&error];
            if (!p) bl_fatal("hair pipeline: %s", error.localizedDescription.UTF8String);
            pipes[key] = p;
        }
        comp[k] = pipes[key];
    }
    for (int i = 0; i < hair_ncaps; i++) {
        struct hair_cap *c = &hair_caps[i];
        if (!seg || seg.length < (NSUInteger)c->nseg * 64)
            seg = [mtl newBufferWithLength:(NSUInteger)c->nseg * 64 options:MTLResourceStorageModePrivate];
        c->hp.ntiles = nt, c->hp.tiles_x = tx, c->hp.tiles_y = ty, c->hp.cap = HAIR_LIST;
        if (env_hair_sim) hsim_run(c);
        // Three encoders, so BL_GPU_STATS=2 shows each stage: the segments, the tile lists,
        // the pixels.
        MTLSize g64 = MTLSizeMake(64, 1, 1);
        for (int stage = 0; stage < 3; stage++) {
            BLCompute *e = stat_compute(stage == 0 ? "hair_seg" : stage == 1 ? "hair_bin" : "hair_fine");
            [e setBytes:&c->hp length:sizeof c->hp atIndex:0];
            [e setBuffer:c->ib offset:0 atIndex:1];
            [e setBuffer:c->cap offset:0 atIndex:2];
            [e setBuffer:c->col offset:0 atIndex:3];
            [e setBuffer:c->strand offset:0 atIndex:4];
            [e setBytes:c->lights length:sizeof c->lights[0] * (c->hp.nlights ? c->hp.nlights : 1) atIndex:5];
            [e setBuffer:seg offset:0 atIndex:6];
            [e setBuffer:count offset:0 atIndex:7];
            [e setBuffer:offs offset:0 atIndex:8];
            [e setBuffer:cursor offset:0 atIndex:9];
            [e setBuffer:list offset:0 atIndex:10];
            [e setBuffer:tfar offset:0 atIndex:11];
            [e setTexture:depth atIndex:0];
            [e setTexture:out atIndex:1];
            if (stage == 0) {
                [e setComputePipelineState:kernel_of(hair_library(), @"hair_clear", &kclear)];
                [e dispatchThreadgroups:MTLSizeMake((nt + 63) / 64, 1, 1) threadsPerThreadgroup:g64];
                [e setComputePipelineState:kernel_of(hair_library(), @"hair_tiledepth", &kdepth)];
                [e dispatchThreadgroups:MTLSizeMake(tx, ty, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [e setComputePipelineState:kernel_of(hair_library(), @"hair_seg", &kseg)];
                [e dispatchThreadgroups:MTLSizeMake((c->nseg + 63) / 64, 1, 1) threadsPerThreadgroup:g64];
            } else if (stage == 1) {
                [e setComputePipelineState:kernel_of(hair_library(), @"hair_scan", &kscan)];
                [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1024, 1, 1)];
                [e setComputePipelineState:kernel_of(hair_library(), @"hair_scatter", &kscatter)];
                [e dispatchThreadgroups:MTLSizeMake((c->nseg + 63) / 64, 1, 1) threadsPerThreadgroup:g64];
            } else {
                [e setComputePipelineState:kernel_of(hair_library(), @"hair_fine", &kfine)];
                [e dispatchThreadgroups:MTLSizeMake(tx, ty, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            [e endEncoding];
        }
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        if (info) {
            rp.colorAttachments[1].texture = info_texture(color);
            rp.colorAttachments[1].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[1].storeAction = MTLStoreActionStore;
        }
        BLRender *r = stat_render(rp, "hair_composite");
        [r setFragmentTexture:out atIndex:0];
        for (int k = 0; k < 1 + info; k++) {
            [r setRenderPipelineState:comp[k]];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [r endEncoding];
        c->ib = c->strand = c->cap = c->col = nil;
    }
    hair_ncaps = 0;
}

static uint32_t draw_prims;  // the draw setup_draw is for: its primitives
// Characters' triangles drawn tessellated (d3d_shader_variant.tess). Metal 4 has no
// tessellator: the shader first runs once on each vertex used, into a buffer (the
// pipeline's pre-pass, which draws nothing), then each triangle is drawn as an instance
// of a grid of env_tess x env_tess triangles over it (d3d9_shader.c). Set by
// d3d_render_draw for setup_draw while it can draw a triangle list that way.
#define TESS_MAX_PATCHES 65536
static int draw_tess;
static id<MTLRenderPipelineState> draw_pso, draw_pre;  // setup_draw's pipeline, and its pre-pass when tessellated

static void draw_patches(BLRender *e, id<MTLBuffer> ib, NSUInteger io, MTLIndexType it, uint32_t ic, NSInteger bv)
{
    static id<MTLBuffer> grid;
    static int grid_for, grid_count;
    int n = env_tess;
    if (grid_for != n) {
        // Grid point (i, j) is vertex i * (n + 1) + j: corner 1 at (n, 0), corner 2 at (0, n);
        // its triangles turn the way the corners do.
        uint16_t idx[16 * 16 * 3], *o = idx;
        for (int i = 0; i < n; i++)
            for (int j = 0; i + j < n; j++) {
                uint16_t a = (uint16_t)(i * (n + 1) + j), b = (uint16_t)(a + n + 1);
                *o++ = a, *o++ = b, *o++ = a + 1;
                if (i + j + 1 < n) *o++ = b, *o++ = b + 1, *o++ = a + 1;
            }
        grid_count = (int)(o - idx);
        grid = [mtl newBufferWithBytes:idx length:sizeof idx options:MTLResourceStorageModeShared];
        grid_for = n;
    }
    // The corners as 32-bit vertex numbers, base vertex added; the range they span.
    NSUInteger po;
    id<MTLBuffer> pb = upload(NULL, (NSUInteger)ic * 4, &po);
    uint32_t *dst = (uint32_t *)((uint8_t *)pb.contents + po);
    const uint8_t *src = (const uint8_t *)ib.contents + io;
    int64_t lo = INT64_MAX, hi = -1;
    for (uint32_t i = 0; i < ic; i++) {
        int64_t v = (int64_t)(it == MTLIndexTypeUInt32 ? ((const uint32_t *)src)[i] : ((const uint16_t *)src)[i]) + bv;
        dst[i] = (uint32_t)v;
        lo = v < lo ? v : lo, hi = v > hi ? v : hi;
    }
    if (lo < 0 || hi < lo) return;
    NSUInteger nv = (NSUInteger)(hi - lo + 1), ro;
    id<MTLBuffer> rb = upload(NULL, nv * 14 * 16, &ro);  // BLVSRaw: 14 float4
    uint32_t round;
    memcpy(&round, &env_tess_round, 4);
    uint32_t tq[4] = {(uint32_t)n, (uint32_t)lo, round, 0};
    [e setRenderPipelineState:draw_pre];
    [e setVertexBuffer:rb offset:ro atIndex:23];
    [e setVertexBytes:tq length:sizeof tq atIndex:25];
    [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:(NSUInteger)lo vertexCount:nv];
    [e vertexBarrier];
    [e setRenderPipelineState:draw_pso];
    [e setVertexBuffer:pb offset:po atIndex:24];
    [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:(NSUInteger)grid_count indexType:MTLIndexTypeUInt16
                 indexBuffer:grid indexBufferOffset:0 instanceCount:ic / 3 baseVertex:0 baseInstance:0];
}

// How many of a shader's float constants a draw uploads (of `all`): up to the last it
// reads. All of them for one that reads them through an address register, and for the
// fixed-function stages.
static NSUInteger consts_used(BLShader *sh, NSUInteger all)
{
    if (!sh->code || sh->info.const_relative) return all;
    NSUInteger n = 1;
    for (int w = 7; w >= 0; w--)
        if (sh->info.const_read[w]) {
            n = 32 * (NSUInteger)w + 32 - (NSUInteger)__builtin_clz(sh->info.const_read[w]);
            break;
        }
    return n < all ? n : all;
}

static void planar_consts(BLRender *e, BLShader *vs, const float vc[256][4], float clip_y);  // planar test
static int setup_draw(struct d3d_state *s, BLRender *e, uint32_t type, struct element *el, int nel,
                      struct pipe_key *k)
{
    BLShader *vs = s->vs ? shader_of(s->vs) : ff_vertex_shader(el, nel);
    BLShader *ps = s->ps ? shader_of(s->ps) : ff_pixel_shader(s);
    memset(k, 0, sizeof *k);
    k->vs = vs->serial, k->ps = ps->serial;
    // Vertex inputs: match the shader's dcl_<usage><index> against the declaration.
    for (int i = 0; i < 16; i++) {
        if (!(vs->info.input_mask & (1u << i))) continue;
        int found = -1;
        for (int j = 0; j < nel; j++)
            if (el[j].usage == vs->info.input_usage[i] && el[j].index == vs->info.input_index[i]) found = j;
        if (found < 0) {
            k->attr[i].format = (uint8_t)MTLVertexFormatFloat4;
            k->attr[i].buffer = 16;
            k->constant[16] = 1;
            k->vsv.input_kind[i] = D3D_IN_FLOAT;
            continue;
        }
        uint8_t kind;
        k->attr[i].format = (uint8_t)decl_format(el[found].type, &kind);
        k->attr[i].offset = el[found].offset;
        k->attr[i].buffer = (uint8_t)el[found].stream;
        k->vsv.input_kind[i] = kind;
    }
    // Pixel shader samplers: texture types (ps_1_x does not declare them) and projection.
    for (uint32_t i = 0; i < D3D_SHADER_MAX_SAMPLERS; i++) {
        if (!(ps->info.sampler_mask & (1u << i))) continue;
        k->psv.tex_kind[i] = (uint8_t)(ps->info.sampler_type[i] ? ps->info.sampler_type[i] : tex_kind_of(s->texture[i]));
        if (ps->info.major == 1 && i < 8 && (s->tss[i][24] & 256)) {  // TEXTURETRANSFORMFLAGS: PROJECTED
            uint32_t n = s->tss[i][24] & 255;
            k->psv.projected[i] = (uint8_t)(n == 3 ? 3 : 4);
        }
    }
    struct obj *rt = s->render_target[0];
    id<MTLTexture> rtt = target_texture(rt);
    k->color_format = (uint16_t)rtt.pixelFormat;
    k->depth_format = s->depth_stencil ? (uint16_t)MTLPixelFormatDepth32Float_Stencil8 : 0;
    const uint32_t *rs = s->rs;
    if (rs[27]) {  // ALPHABLENDENABLE
        uint32_t src = rs[19], dst = rs[20];
        if (src == 12) src = 5, dst = 6;   // BOTHSRCALPHA
        if (src == 13) src = 6, dst = 5;   // BOTHINVSRCALPHA
        if (src == 1 && dst == 4 && env_shadow_show) src = 2, dst = 1;  // debugging: draw shadows opaque
        k->blend[0] = 1, k->blend[1] = src, k->blend[2] = dst, k->blend[3] = rs[171];
        if (rs[206]) {  // SEPARATEALPHABLENDENABLE
            k->blend[4] = rs[207], k->blend[5] = rs[208], k->blend[6] = rs[209];
        } else {
            k->blend[4] = src, k->blend[5] = dst, k->blend[6] = rs[171];
            // For Unreal (BL_UE_PLAY), what goes over the world is laid over Unreal's picture by
            // its alpha, so the back buffer's alpha must be the coverage, a + dst * (1 - a),
            // not the a * a that blending it like the colour gives.
            if (src == 5 && dst == 6 && rt == s->back_buffer && ue_play()) k->blend[4] = 2;
        }
    }
    k->write_mask = rs[168] & 15;
    shadow_variant(s, ps, k);
    if (lightmap_draw && ps->code) {
        k->psv.lightmap = (uint8_t)lightmap_stages;
        k->psv.rebake = (uint8_t)lightmap_rebaked(lightmap_draw);
    }
    k->point = type == 1;
    for (int b = 0; b < 16; b++) k->stride[b] = (uint16_t)s->stream_stride[b];
    k->stride[16] = 16;
    // In the world view's passes, draws that replace the colour also replace the
    // reflection info: what their reflection cubemaps added, or nothing.
    if (enc_info) {
        k->info = !rs[27] && (rs[168] & 7) && !(ps->info.color_outputs & 2) ? 2 : 1;
        k->psv.reflection_info = k->info == 2;
        // Characters: skinned, their vertices carrying blend weights or bone indices. Contact
        // shadows alone only need them marked (skin 2).
        if ((env_sss || contact_on()) && k->info == 2 && s->vs)
            for (int i = 0; i < 16; i++)
                if ((vs->info.input_mask & (1u << i)) && (vs->info.input_usage[i] == 1 || vs->info.input_usage[i] == 2))
                    k->psv.skin = env_sss ? 1 : 2;
        // Hair strips are shaded as hair whatever the options, which needs the character
        // path (skin 1); without skin scattering nothing reads what that marks.
        if (hair_swap && hair_swap->vb && k->info == 2 && s->vs) k->psv.skin = 1;
        // Eyeballs: a few dozen triangles with a 128x128 colour texture, in a character's
        // vertex layout (with bone weights or indices, though their shader reads neither).
        if (env_sss && env_sss_eyes && k->info == 2 && draw_prims <= 64 && s->texture[0] &&
            s->texture[0]->width == 128 && s->texture[0]->height == 128)
            for (int i = 0; i < nel; i++)
                if (el[i].usage == 1 || el[i].usage == 2) k->psv.skin = 3;
        // A character's detail normal map (tex_detail.m), when one was made for its texture;
        // a flat one otherwise (hair, teeth), for the same shine and light.
        detail_map = nil, detail_color = nil, detail_face = 0, detail_mask = nil;
        struct obj *t0 = s->texture[0];
        if (k->psv.skin == 1 && env_detail > 0 && t0 && t0->type == OBJ_TEXTURE && t0->subs[0] && t0->subs[0]->mem &&
            !drawn_as_game(t0->tex_name)) {
            id<MTLTexture> color = nil;
            detail_map = detail_normal_timed(mtl, t0->serial, 0, t0->fills, t0->width, t0->height, t0->format, bl_g2h(t0->subs[0]->mem),
                                          t0->subs[0]->pitch, &color);
            detail_color = env_upscale_off ? nil : color;
            detail_face = detail_map && bl_detail_is_face(t0->serial, t0->width, t0->height);
            if (detail_map) detail_mask = bl_detail_skin_mask(t0->serial, t0->width, t0->height);
            if (hair_swap && hair_swap->tex) detail_color = hair_swap->tex;
            if (hair_swap && !hair_swap->vb && hair_swap->base_tex && !env_upscale_off) detail_color = hair_swap->base_tex;
            // Hair: alpha-tested and without a map of its own (hair textures get none),
            // fading near what was drawn before it once hair_before_draw has its depth.
            if (!detail_map) {
                detail_map = bl_detail_flat(mtl);
                if (rs[15])
                    k->psv.hair = env_hair_fade > 0 && hair_depth && hair_depth_frame == frames &&
                                          hair_depth.width == target_texture(s->depth_stencil).width
                                      ? 2
                                      : 1;
            }
            k->psv.detail = 1;
            k->vsv.smooth_normal = k->psv.detail;
            k->vsv.tess = draw_tess && view_state == 1;
        }
        // Eyeballs: no map, but the upscaled colour texture when there is one.
        if (k->psv.skin == 3 && !env_upscale_off && t0 && t0->type == OBJ_TEXTURE && t0->subs[0] && t0->subs[0]->mem) {
            id<MTLTexture> color = nil;
            detail_normal_timed(mtl, t0->serial, 0, t0->fills, t0->width, t0->height, t0->format, bl_g2h(t0->subs[0]->mem),
                             t0->subs[0]->pitch, &color);
            detail_color = color;
        }
    }
    // Hair strands, drawn as points to capture them (d3d9_shader.h, variant strand) for
    // hair_run, lit as the game lights them: hair_run shines them itself.
    if (hair_swap && hair_swap->strand) {
        k->vsv.strand = k->psv.strand = 1;
        k->psv.detail = k->psv.hair = k->psv.skin = 0;
        k->vsv.smooth_normal = 1, k->vsv.tess = 0;
    }
    // The game's own fringe beside strands, swayed by their physics (hair_sim.inc hs_sway), in
    // the world view. Only its own draw: the strands' swap holds the same buffer, which is far
    // too small for their points.
    if (hair_swap && hair_swap->sway_buf && !hair_swap->strand && env_hair_sim && view_state != 2 && enc_color &&
        enc_color == s->back_buffer)
        k->vsv.sway = 1;
    // The surfaces' colour likewise, marked in its alpha: props (2) for the contact shadows,
    // with a vertex shader, not skinned, and no second set of texture coordinates; the map's
    // brushes and displacements (3), which read their lightmaps with one, for the bounced
    // light (their light from other surfaces is baked in already). The map's decals and
    // posters (lightmapped, blended by their alpha, with a depth bias) are blended in over
    // the wall's (4), so the live lamps light the sign and not the bricks under it.
    if (enc_albedo) {
        k->albedo = !rs[27] && (rs[168] & 7) && !(ps->info.color_outputs & 4) ? 2 : 1;
        int skinned = 0, lightmapped = 0;
        for (int i = 0; s->vs && i < 16; i++)
            if (vs->info.input_mask & (1u << i)) {
                skinned |= vs->info.input_usage[i] == 1 || vs->info.input_usage[i] == 2;
                lightmapped |= vs->info.input_usage[i] == 5 && vs->info.input_index[i] == 1;
            }
        int kind = !s->vs || skinned ? 1 : lightmapped ? 3 : 2;
        if (k->albedo == 1 && kind == 3 && (rs[168] & 7) && !(ps->info.color_outputs & 4) && (rs[195] || rs[175]) &&
            k->blend[0] && k->blend[1] == 5 && k->blend[2] == 6 && k->blend[3] <= 1)  // SRCALPHA, INVSRCALPHA, ADD
            k->albedo = 3, kind = 4;
        k->psv.albedo = k->albedo >= 2 ? (uint8_t)kind : 0;
    }
    // And their facing (shader draws only). The map's see-through lightmapped surfaces (a
    // shore's sand laid over the beach) leave the facing alone but are lit as the rest are,
    // with their bumps and the frame's lights, or a line shows where they meet.
    if (enc_surface) {
        int shaded = (rs[168] & 7) && ps->code && !(ps->info.color_outputs & 8);
        k->surface = !rs[27] && shaded ? 2 : 1;
        k->psv.surface = k->surface == 2 || (shaded && rs[27] && k->psv.lightmap);
        // And how far they stand out, written with the facing (variant surface 2).
        if (enc_disp) {
            k->disp = k->surface;
            if (k->disp == 2 && k->psv.surface) k->psv.surface = 2;
            // Characters (skinned) write no facing: their low-poly faces' creases (the nose,
            // the brows) are not corners to round, and rounding them drew hard light lines.
            if (k->psv.surface == 2 && s->vs)
                for (int i = 0; i < 16; i++)
                    if ((vs->info.input_mask & (1u << i)) && (vs->info.input_usage[i] == 1 || vs->info.input_usage[i] == 2))
                        k->psv.surface = 3;
        }
    }
    // A see-through shader draw over the surfaces (SRCALPHA, INVSRCALPHA: posters, smoke,
    // glass) takes as much of their facing away as it covers (d3d_shader_variant
    // disp_alpha), so its edges are not rounded with the wall's under it.
    if (enc_disp && k->disp == 1 && ps->code && (rs[168] & 7) && k->blend[0] && k->blend[1] == 5 && k->blend[2] == 6) {
        k->disp = 3, k->psv.disp_alpha = 1;
    }
    // FSR 3's reactive mask: a solid draw clears it; a see-through one marks it by its alpha
    // (SRCALPHA, INVSRCALPHA, or premultiplied ONE, INVSRCALPHA) or by the light it adds
    // (ONE, ONE; SRCALPHA, ONE: that times its alpha). Decals (a depth bias) move with the
    // surface under them and darkening ones (ZERO or DESTCOLOR first: shadows) change no
    // light of their own, so neither marks it.
    if (enc_reactive) {
        uint32_t src = k->blend[1], dst = k->blend[2];
        if (!(rs[168] & 7) || (ps->code && !(ps->info.color_outputs & 1))) k->reactive = 1;
        else if (!k->blend[0]) k->reactive = 2, k->psv.reactive = 1;
        else if (rs[195] || rs[175] || src == 1 || src == 9) k->reactive = 1;
        else k->reactive = 3, k->psv.reactive = (uint8_t)(dst == 6 && (src == 5 || src == 2) ? 2 : src == 5 ? 4 : 3);
    }
    if (k->psv.hair && hair_pass >= 2) {  // SRCALPHA, INVSRCALPHA, ADD
        k->blend[0] = 1, k->blend[1] = k->blend[4] = 5, k->blend[2] = k->blend[5] = 6, k->blend[3] = k->blend[6] = 1;
        k->info = 1;
        if (k->albedo) k->albedo = 1;
        if (k->surface) k->surface = 1, k->psv.surface = 0;
        if (k->disp) k->disp = 1, k->psv.disp_alpha = 0;
        if (k->reactive) k->reactive = 1, k->psv.reactive = 0;
    }
    if (overlay_depth) {  // depth alone: no colour, nothing blended
        memset(k->blend, 0, sizeof k->blend);
        k->write_mask = 0;
        if (k->info) k->info = 1;
        if (k->albedo) k->albedo = 1;
        if (k->surface) k->surface = 1;
        if (k->disp) k->disp = 1, k->psv.disp_alpha = 0;
        if (k->reactive) k->reactive = 1, k->psv.reactive = 0;
        k->psv.dither = 1;
    }

    // A held rain draw, lit by the finished world view (the rain after the upscaler).
    k->psv.rain = rain_now && hdr_world && hdr_world_frame == frames;

    id<MTLFunction> vf = shader_function(vs, &k->vsv), pf = shader_function(ps, &k->psv);
    id<MTLRenderPipelineState> pso = vf && pf ? pipeline(k, vf, pf) : nil;
    if (!pso) return 0;
    if (k->psv.rain) [e setFragmentTexture:hdr_world atIndex:20];
    draw_pso = pso;
    draw_pre = k->vsv.tess ? objc_getAssociatedObject(pso, &tess_pre_key) : nil;
    [e setRenderPipelineState:pso];
    [e setDepthStencilState:depth_state(s, s->depth_stencil != NULL)];
    [e setStencilReferenceValue:rs[57] & 0xFF];
    uint32_t bf = rs[193];
    [e setBlendColorRed:(bf >> 16 & 255) / 255.0f green:(bf >> 8 & 255) / 255.0f blue:(bf & 255) / 255.0f
                  alpha:(bf >> 24) / 255.0f];
    [e setFrontFacingWinding:planar_now ? MTLWindingCounterClockwise : MTLWindingClockwise];  // planar test: mirrored
    [e setCullMode:rs[22] == 2 ? MTLCullModeFront : rs[22] == 3 ? MTLCullModeBack : MTLCullModeNone];
    [e setTriangleFillMode:rs[8] == 2 ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
    [e setDepthBias:u2f(rs[195]) * 16777215.0f slopeScale:u2f(rs[175]) clamp:0];

    // Constants: the game's, with the shader's own definitions on top.
    float vc[256][4];
    memcpy(vc, s->vs_f, sizeof vc);
    for (int i = 0; i < vs->info.ndefs; i++)
        if (vs->info.defs[i].reg < 256) memcpy(vc[vs->info.defs[i].reg], vs->info.defs[i].value, 16);
    if (vs->ff_vertex) {
        float m[16], t[16];
        if (vs->ffv.positiont) {
            vc[0][0] = (float)s->viewport[0], vc[0][1] = (float)s->viewport[1];
            vc[0][2] = s->viewport[2] ? 1.0f / s->viewport[2] : 0, vc[0][3] = s->viewport[3] ? 1.0f / s->viewport[3] : 0;
        } else {
            mat_mul((const float *)s->transform[24], (const float *)s->transform[2], t);  // WORLD * VIEW
            mat_mul(t, (const float *)s->transform[3], m);                              // * PROJECTION
            for (int j = 0; j < 4; j++)
                for (int i = 0; i < 4; i++) vc[j][i] = m[4 * i + j];  // columns
        }
    }
    [e setVertexBytes:vc length:consts_used(vs, 256) * sizeof vc[0] atIndex:20];
    // The world view on the back buffer may pass white (its float format), unless its
    // blending weighs by colour (SRCCOLOR, INVSRCCOLOR, DESTCOLOR, INVDESTCOLOR), which
    // takes 0 to 1 as D3D9 gives it. The view model and HUD (after post_apply's tone map)
    // stay within white. With HDR its lighting may pass white on the way as well, where
    // D3D9 clamps it (the vertices' colours, vp color_max, and the fixed-function stages,
    // pp stage_max), so characters and props under a lamp go past white like the walls
    // beside them (rebake section); and the bright parts of what it adds on (ONE or
    // SRCALPHA onto ONE: the lamps' glow sprites) go up to the tone map's peak (pp out_gain).
    int world_float = 0, added = 0;
    if (view_state == 1 && !menu_frame && s->render_target[0] == s->back_buffer &&
        target_texture(s->back_buffer).pixelFormat == MTLPixelFormatRGBA16Float) {
        int by_colour = 0;
        for (int i = 1; i <= 2 && k->blend[0]; i++) by_colour |= k->blend[i] == 3 || k->blend[i] == 4 || k->blend[i] == 9 || k->blend[i] == 10;
        world_float = !by_colour;
        added = k->blend[0] && (k->blend[1] == 2 || k->blend[1] == 5) && k->blend[2] == 2 && k->blend[3] <= 1;
    }
    int hdr_lit = world_float && env_hdr && hdr_peak() > 1.001f;
    struct d3d_vs_params vp;
    memset(&vp, 0, sizeof vp);
    vp.color_max = hdr_lit ? 64 : 1;
    memcpy(vp.i, s->vs_i, sizeof vp.i);
    memcpy(vp.b, s->vs_b, sizeof vp.b);
    for (int i = 0; i < vs->info.ndefis; i++)
        if (vs->info.defis[i].reg < 16) memcpy(vp.i[vs->info.defis[i].reg], vs->info.defis[i].value, 16);
    for (int i = 0; i < vs->info.ndefbs; i++)
        if (vs->info.defbs[i].reg < 16) vp.b[vs->info.defbs[i].reg] = vs->info.defbs[i].value;
    // Half a pixel of what is drawn: the texture's pixels (larger or smaller than the game's
    // when the target is drawn at another size, as set_viewport).
    float vsx = rt->width ? (float)rtt.width / rt->width : 1, vsy = rt->height ? (float)rtt.height / rt->height : 1;
    vp.inv_viewport[0] = s->viewport[2] ? 1.0f / (s->viewport[2] * vsx) : 0;
    vp.inv_viewport[1] = s->viewport[3] ? 1.0f / (s->viewport[3] * vsy) : 0;
    // The game projects 3D views for a 4:3 screen whatever the resolution, so wider
    // modes come out stretched sideways. Perspective draws whose projection aspect is
    // narrower than the viewport are scaled up vertically to undo it (the view keeps
    // its width and loses some height), so the game's culling, made for that width,
    // still matches. The projection aspect is the ratio of the y and x scales: rows
    // c9 and c8 of the view-projection (Source's cViewProj), or PROJECTION _22/_11 for
    // fixed-function draws. 2D draws (last row 0 0 0 1) are left alone.
    // BL_WIDESCREEN=stretch keeps the game's own picture.
    vp.clip_y = 1;
    float aspect = s->viewport[3] ? (float)s->viewport[2] / (float)s->viewport[3] : 0;
    const float *w_row = vs->ff_vertex ? vc[3] : vc[11];
    int perspective = !(vs->ff_vertex && vs->ffv.positiont) &&
                      (w_row[0] != 0 || w_row[1] != 0 || w_row[2] != 0 || w_row[3] != 1);
    int to_back_buffer = enc_color && enc_color == s->back_buffer;
    // A world view has its camera away from the origin; the main menu's smoke is drawn
    // with a camera at the origin (the w row has no translation), like a sky box.
    if (!planar_now && perspective && to_back_buffer && fabsf(w_row[3]) > 1e-4f) frame_has_3d++;
    // Screens with no world view (the main menu, loading screens) fill the window's width
    // like everything else.
    if (env_widescreen && aspect > 4.0f / 3.0f + 0.01f && perspective) {
        float proj = 0;
        if (vs->ff_vertex) {
            const float *p = (const float *)s->transform[3];
            if (p[0] != 0) proj = p[5] / p[0];
        } else {
            float lx = sqrtf(vc[8][0] * vc[8][0] + vc[8][1] * vc[8][1] + vc[8][2] * vc[8][2]);
            float ly = sqrtf(vc[9][0] * vc[9][0] + vc[9][1] * vc[9][1] + vc[9][2] * vc[9][2]);
            if (lx != 0) proj = ly / lx;
        }
        if (proj > 0 && aspect > proj * 1.01f) vp.clip_y = aspect / proj;
    }
    if (!planar_now && perspective && to_back_buffer && fabsf(w_row[3]) > 1e-4f && s->viewport[2] == rt->width &&
        s->viewport[3] == rt->height && u2f(s->viewport[4]) == 0 && u2f(s->viewport[5]) >= 0.99f) {
        const float(*r)[4] = vs->ff_vertex ? vc : vc + 8;
        note_projection(r[0], r[1], r[2], r[3], vp.clip_y);
        // The camera for the motion vectors: from draws without bones (a character's
        // constants may hold something else).
        int skinned = 0;
        for (int i = 0; i < nel; i++) skinned |= el[i].usage == 1 || el[i].usage == 2;
        if (view_state != 2 && !skinned) taa_note_camera(r[0], r[1], r[2], r[3], vp.clip_y);
    }
    // The world view's draws (not the view model's, drawn with a narrowed depth range,
    // nor a menu's) move by this frame's offset, on top of D3D9's half pixel.
    int jittered = 0;
    if (perspective && to_back_buffer && !menu_frame && view_state != 2 && fabsf(w_row[3]) > 1e-4f &&
        u2f(s->viewport[5]) >= 0.99f && s->viewport[2] && s->viewport[3]) {
        jittered = taa_jitter[0] != 0 || taa_jitter[1] != 0;
        vp.inv_viewport[0] += 2 * taa_jitter[0] / (s->viewport[2] * vsx);
        vp.inv_viewport[1] += 2 * taa_jitter[1] / (s->viewport[3] * vsy);
    }
    set_viewport(s, e, (uint32_t)rtt.width, (uint32_t)rtt.height);
    [e setVertexBytes:&vp length:sizeof vp atIndex:21];
    // planar test: drawn again for the mirror, or one to note for it
    if (planar_now) planar_consts(e, vs, (const float(*)[4])vc, vp.clip_y);
    planar_draw_ok = perspective && to_back_buffer && !menu_frame && view_state == 1 && fabsf(w_row[3]) > 1e-4f &&
                     u2f(s->viewport[5]) >= 0.99f && s->viewport[2] == rt->width && s->viewport[3] == rt->height;
    // A character or object in the world view, for its own motion (BLMotionDraw).
    motion_now = nil;
    if (!planar_now && s->vs && perspective && to_back_buffer && !menu_frame && view_state != 2 && fabsf(w_row[3]) > 1e-4f &&
        !k->vsv.strand && s->viewport[2] == rt->width && s->viewport[3] == rt->height && u2f(s->viewport[5]) >= 0.99f) {
        int skinned = 0;
        for (int i = 0; i < 16; i++)
            if ((vs->info.input_mask & (1u << i)) && (vs->info.input_usage[i] == 1 || vs->info.input_usage[i] == 2))
                skinned = 1;
        // A rigid draw only when solid: a see-through beam or glow owns no depth to move.
        if (skinned || (!k->blend[0] && s->rs[14])) {
            motion_now = [BLMotionDraw new];
            motion_now->vs = vs;
            motion_now->key = *k;
            motion_now->c = [NSData dataWithBytes:vc length:sizeof vc];
            motion_now->vp = vp;
            motion_now->rigid = !skinned;
        }
    }
    if (k->vsv.tess) [e setVertexBytes:&view_proj length:sizeof view_proj atIndex:22];
    if (k->vsv.strand) hair_capture(s, e, vsx, vsy, &vp);
    if (k->vsv.sway) [e setVertexBuffer:hair_swap->sway_buf offset:0 atIndex:24];

    float pc[224][4];
    memcpy(pc, s->ps_f, sizeof pc);
    for (int i = 0; i < ps->info.ndefs; i++)
        if (ps->info.defs[i].reg < 224) memcpy(pc[ps->info.defs[i].reg], ps->info.defs[i].value, 16);
    if (!ps->code) {  // fixed-function stages read TEXTUREFACTOR from c0
        uint32_t f = rs[60];
        pc[0][0] = (f >> 16 & 255) / 255.0f, pc[0][1] = (f >> 8 & 255) / 255.0f;
        pc[0][2] = (f & 255) / 255.0f, pc[0][3] = (f >> 24) / 255.0f;
    }
    [e setFragmentBytes:pc length:consts_used(ps, 224) * sizeof pc[0] atIndex:0];
    struct d3d_ps_params pp;
    memset(&pp, 0, sizeof pp);
    // A prop's tag (d3d_shader_variant albedo 2), from its vertices' buffer and place in it:
    // the contact shadows let a prop shade other props but not itself.
    if (k->psv.albedo == 2 && s->stream[0]) {
        uint64_t h = (s->stream[0]->serial * 0x9E3779B97F4A7C15ull) ^ ((uint64_t)s->stream_offset[0] * 0xC2B2AE3D27D4EB4Full);
        pp.tag = (float)(66 + (h >> 32) % 120) / 255.0f;
    }
    if (k->psv.albedo && env_gi) pp.glow = (float)texture_glow(s->texture[0]);
    // How far past white (world_float, hdr_lit above).
    pp.out_max = world_float ? 64 : 1;
    pp.stage_max = hdr_lit ? 64 : 1;
    pp.out_gain = hdr_lit && added ? hdr_peak() : 1;
    pp.atest = jittered ? (float)(taa_phase + 1) : 0;
    memcpy(pp.i, s->ps_i, sizeof pp.i);
    memcpy(pp.b, s->ps_b, sizeof pp.b);
    for (int i = 0; i < ps->info.ndefis; i++)
        if (ps->info.defis[i].reg < 16) memcpy(pp.i[ps->info.defis[i].reg], ps->info.defis[i].value, 16);
    for (int i = 0; i < ps->info.ndefbs; i++)
        if (ps->info.defbs[i].reg < 16) pp.b[ps->info.defbs[i].reg] = ps->info.defbs[i].value;
    for (int i = 0; i < 8; i++) {
        for (int j = 0; j < 4; j++) pp.bumpenv[i][j] = u2f(s->tss[i][7 + j]);  // BUMPENVMAT00..11
        pp.bumpenv_l[i][0] = u2f(s->tss[i][22]), pp.bumpenv_l[i][1] = u2f(s->tss[i][23]);
    }
    pp.alpha_func = rs[15] ? rs[25] : 8;  // ALPHATESTENABLE, ALPHAFUNC
    // The rain, falling while its drops or splashes are drawn (the rain effects section).
    for (int i = 0; i < 8; i++)
        if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] && s->texture[i]->type == OBJ_TEXTURE && s->texture[i]->rain)
            wet_rain_frame = frames;
    // The most any of its textures' materials reflects (reflection info without a cubemap).
    for (int i = 0; i < 8 && ssr_on(); i++)
        if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] && s->texture[i]->type == OBJ_TEXTURE)
            pp.gloss = fmaxf(pp.gloss, s->texture[i]->gloss);
    // How its material takes the rain (and, with reflections, which ground is hard, for the
    // dry ground's sheen): the most any of its textures' does, none with a soft one.
    for (int i = 0, soft = 0; i < 8 && (wet_on() || ssr_on()) && !soft; i++)
        if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] && s->texture[i]->type == OBJ_TEXTURE) {
            int w = s->texture[i]->wet;
            if (w < 0) soft = 1, pp.wet = 0;
            else pp.wet = fmaxf(pp.wet, (float)w);
        }
    pp.alpha_ref = (rs[24] & 255) / 255.0f;
    if (k->psv.hair && hair_soft_on() && (pp.alpha_func == 5 || pp.alpha_func == 7)) {  // GREATER(EQUAL)
        pp.alpha_ref = fmaxf(pp.alpha_ref, env_hair_soft);
        if (hair_pass == 2) pp.alpha_func = 2;  // LESS: what the solid pass left
    }
    if (overlay_depth) pp.alpha_func = 8;  // ALWAYS: the dither decides
    if (rs[28]) {  // FOGENABLE
        uint32_t c = rs[34];
        pp.fog_color[0] = (c >> 16 & 255) / 255.0f, pp.fog_color[1] = (c >> 8 & 255) / 255.0f;
        pp.fog_color[2] = (c & 255) / 255.0f, pp.fog_color[3] = 1;
        uint32_t table = rs[35];  // FOGTABLEMODE: 0 none, 1 exp, 2 exp2, 3 linear
        pp.fog_mode = table == 3 ? 2 : table == 1 ? 3 : table == 2 ? 4 : 1;
        pp.fog_start = u2f(rs[36]), pp.fog_end = u2f(rs[37]), pp.fog_density = u2f(rs[38]);
    }
    if (k->psv.surface) {
        id<MTLTexture> pm = nil, hm = nil;
        int rock = 0, ground = 0;
        for (int i = 0; i < 8 && !pm; i++)
            if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] && s->texture[i]->type == OBJ_TEXTURE)
                if ((pm = (__bridge id<MTLTexture>)s->texture[i]->pbr))
                    pp.metal = s->texture[i]->metal, hm = (__bridge id<MTLTexture>)s->texture[i]->pom,
                    rock = s->texture[i]->rock, ground = s->texture[i]->wet == 2;
        pp.pbr = pm != nil;
        pp.spec = env_pbr_spec;
        if (rock == 2 || (rock && draw_remodelled) || draw_brush_remodelled) hm = nil;  // relief in the geometry
        pp.graze = hm && ground ? 1 : 0, pp.pom_max = env_pom_ground;
        pp.pom = hm ? env_pom_depth * (rock ? env_pom_rock : 1) : 0, pp.pom_dist = env_pom_dist;
        pp.cavity = hm && rock ? 1 : k->psv.surface >= 2 && hm && !ground ? env_ssdm_cavity : 0;
        pp.grain = rock == 2 ? 0.8f : 0;  // cliffs' textures stretch over the whole cliff
        [e setFragmentTexture:pm ? pm : bl_detail_flat(mtl) atIndex:12];
        [e setFragmentTexture:hm ? hm : bl_detail_flat(mtl) atIndex:19];
        id<MTLTexture> ct = target_texture(s->render_target[0]);
        pp.view[0] = view_proj.p00, pp.view[1] = view_proj.p11;
        pp.view[2] = 2.0f / (float)ct.width, pp.view[3] = 2.0f / (float)ct.height;
        pp.bump = env_pbr_bump;
        // The frame's lights for the bumps' shading (ps_surface).
        float wl[1 + 4 * FOG_LIGHTS][4] = {{(float)(pm && (env_pbr_bump > 0 || env_pbr_spec > 0) ? view_lights() : 0)}};
        for (int i = 0; i < (int)wl[0][0]; i++) memcpy(wl[1 + 4 * i], &frame_lights[i], sizeof frame_lights[i]);
        [e setFragmentBytes:wl length:sizeof wl[0] * (NSUInteger)(1 + 4 * (int)wl[0][0]) atIndex:4];
    }
    [e setFragmentBytes:&pp length:sizeof pp atIndex:1];
    if (k->psv.detail) detail_bind(e);
    if (k->psv.hair >= 2) [e setFragmentTexture:hair_depth atIndex:14];
    shadow_draw(s, e, k, vs->ff_vertex ? (const float(*)[4])vc : (const float(*)[4])vc + 8, &vp);
    if (k->psv.lightmap)
        [e setFragmentTexture:k->psv.rebake ? lightmap_rebake_rects(lightmap_draw) : lightmap_rects(lightmap_draw)
                      atIndex:13];
    if (k->psv.rebake) {
        [e setFragmentTexture:lightmap_rebake_page(lightmap_draw, 0) atIndex:16];
        [e setFragmentTexture:lightmap_rebake_page(lightmap_draw, 1) atIndex:17];
        [e setFragmentTexture:lightmap_rebake_page(lightmap_draw, 2) atIndex:21];
    }

    for (uint32_t i = 0; i < D3D_SHADER_MAX_SAMPLERS; i++) {
        if (!(ps->info.sampler_mask & (1u << i))) continue;
        struct obj *t = s->texture[i];
        id<MTLTexture> mt = t ? texture_of(t) : dummy_texture(k->psv.tex_kind[i]);
        if (tex_kind_of(t) != k->psv.tex_kind[i]) mt = dummy_texture(k->psv.tex_kind[i]);
        if (i == 0 && (k->psv.detail || k->psv.skin == 3) && detail_color) mt = detail_color;
        // Hair strips always with their own texture, even drawn plain (the game's
        // texture does not fit them).
        if (i == 0 && hair_swap && hair_swap->vb && hair_swap->tex) mt = hair_swap->tex;
        [e setFragmentTexture:mt atIndex:i];
        [e setFragmentSamplerState:sampler_state(s->ss[i], mt.mipmapLevelCount > 1) atIndex:i];
    }
    [e setVertexBuffer:zero_buffer offset:0 atIndex:16];
    return 1;
}

// Index data for a draw, as 16- or 32-bit indices in upload space. Triangle fans
// become lists.
static id<MTLBuffer> index_data(uint32_t type, const void *src, int is32, uint32_t prims, uint32_t *count,
                                NSUInteger *offset, MTLIndexType *itype)
{
    uint32_t n = index_count(type, prims);
    *count = n;
    *itype = is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
    if (type != 6) return upload(src, (NSUInteger)n * (is32 ? 4 : 2), offset);
    id<MTLBuffer> b = upload(NULL, (NSUInteger)n * 4, offset);
    uint32_t *out = (uint32_t *)((uint8_t *)b.contents + *offset);
    for (uint32_t i = 0; i < prims; i++) {
        uint32_t a = 0, c = i + 1, d = i + 2;
        if (src) {
            a = is32 ? ((const uint32_t *)src)[0] : ((const uint16_t *)src)[0];
            c = is32 ? ((const uint32_t *)src)[i + 1] : ((const uint16_t *)src)[i + 1];
            d = is32 ? ((const uint32_t *)src)[i + 2] : ((const uint16_t *)src)[i + 2];
        }
        out[3 * i] = a, out[3 * i + 1] = c, out[3 * i + 2] = d;
    }
    *itype = MTLIndexTypeUInt32;
    return b;
}

// Hair redrawn as strips (tex_detail.h bl_detail_hair), for an indexed triangle draw of a
// skinned character whose texture has strips made for it: the strips in the draw's own
// vertex layout, each vertex a copy of the game's nearest vertex of this draw (so it
// follows the same bones) with the strip's position, normal and texture coordinates,
// placed by fitting the strips' anchors onto the draw's vertices (scale, a turn between
// axes, offset). For a texture with only a part to keep (the hair ties), the draw's
// triangles inside that part of the texture. Made once per mesh; NULL when not hair.
// Keyed by the mesh and the buffers' serials (they are dropped with the buffers, swaps_forget).
struct hair_key { const void *m; uint64_t vb, ib; uint32_t voff, start, count; int32_t base; };
static NSMutableDictionary<NSData *, NSValue *> *hair_swaps;
static struct lookaside hair_la;  // in front of hair_swaps

static struct hair_swap *hair_swap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                       uint32_t count, int32_t base_vertex)
{
    if (!env_hair_mesh || view_state != 1 || !s->vs || !s->indices) return NULL;
    struct obj *t0 = s->texture[0];
    if (!t0 || t0->type != OBJ_TEXTURE || !t0->subs[0] || !t0->subs[0]->mem) return NULL;
    const struct element *pe = NULL, *ne = NULL, *te = NULL;
    int skinned = 0;
    for (int i = 0; i < nel; i++) {
        if (el[i].usage == 1 || el[i].usage == 2) skinned = 1;
        if (el[i].usage == 0 && el[i].index == 0 && el[i].type == 2) pe = &el[i];
        if (el[i].usage == 3 && el[i].index == 0 && el[i].type == 2) ne = &el[i];
        if (el[i].usage == 5 && el[i].index == 0 && el[i].type == 1) te = &el[i];
    }
    if (!skinned || !pe || !te) return NULL;
    for (int i = 0; i < nel; i++)
        if (el[i].stream != pe->stream) return NULL;
    id<MTLTexture> color;
    detail_normal_timed(mtl, t0->serial, 0, t0->fills, t0->width, t0->height, t0->format, bl_g2h(t0->subs[0]->mem), t0->subs[0]->pitch,
                     &color);
    const struct bl_hair_mesh *m = bl_detail_hair(mtl, t0->serial, t0->width, t0->height);
    struct obj *vbo = s->stream[pe->stream], *ibo = s->indices;
    if (!m || !vbo || !vbo->mem) return NULL;
    struct hair_key key = {m, vbo->serial, ibo->serial, s->stream_offset[pe->stream], start, count, base_vertex};
    void *seen;
    if (la_get(&hair_la, &key, sizeof key, &seen)) return seen;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!hair_swaps) hair_swaps = [NSMutableDictionary new];
    NSValue *known = hair_swaps[kd];
    if (known) {
        la_put(&hair_la, &key, sizeof key, known.pointerValue);
        return known.pointerValue;
    }
    hair_swaps[kd] = [NSValue valueWithPointer:NULL];
    la_put(&hair_la, &key, sizeof key, NULL);
    int is32 = ibo->format == 102;
    uint32_t stride = s->stream_stride[pe->stream], ni = count * 3;
    if ((uint64_t)(start + ni) * (is32 ? 4 : 2) > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * (is32 ? 4 : 2);
    const uint8_t *vb = (const uint8_t *)bl_g2h(vbo->mem) + s->stream_offset[pe->stream];
    size_t vsize = vbo->size - s->stream_offset[pe->stream];
#define HAIR_INDEX(i) (is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i])
    for (uint32_t i = 0; i < ni; i++)
        if ((size_t)((int64_t)base_vertex + HAIR_INDEX(i) + 1) * stride > vsize) return NULL;
    struct hair_swap *hs = calloc(1, sizeof *hs);
    if (!m->nverts) {  // keep the triangles inside m->keep
        uint32_t *keep = malloc((size_t)ni * 4), nk = 0;
        for (uint32_t t = 0; t < count; t++) {
            float u = 0, v = 0;
            for (int c = 0; c < 3; c++) {
                const float *uv = (const float *)(vb + (size_t)(base_vertex + HAIR_INDEX(t * 3 + c)) * stride + te->offset);
                u += uv[0] / 3, v += uv[1] / 3;
            }
            if (u >= m->keep[0] - 0.01f && u <= m->keep[2] + 0.01f && v >= m->keep[1] - 0.01f && v <= m->keep[3] + 0.01f)
                for (int c = 0; c < 3; c++) keep[nk++] = HAIR_INDEX(t * 3 + c);
        }
        hs->nidx = nk;
        if (nk) hs->ib = [mtl newBufferWithBytes:keep length:(NSUInteger)nk * 4 options:MTLResourceStorageModeShared];
        free(keep);
        fprintf(stderr, "[metal] hair: %u of %u triangles kept\n", nk / 3, count);
        hair_swaps[kd] = [NSValue valueWithPointer:hs];
        la_put(&hair_la, &key, sizeof key, hs);
        return hs;
    }
    // The draw's vertices.
    uint32_t *ids = malloc((size_t)ni * 4), nid = 0;
    for (uint32_t i = 0; i < ni; i++) {
        uint32_t id = (uint32_t)(base_vertex + (int32_t)HAIR_INDEX(i));
        int dup = 0;
        for (uint32_t j = 0; j < nid && !dup; j++) dup = ids[j] == id;
        if (!dup) ids[nid++] = id;
    }
#undef HAIR_INDEX
    float(*mp)[3] = malloc((size_t)nid * 12);
    for (uint32_t j = 0; j < nid; j++) memcpy(mp[j], vb + (size_t)ids[j] * stride + pe->offset, 12);
    // Fit: q = sc * R a + t, R one of the 48 signed axis permutations.
    double cm[3] = {0}, ca[3] = {0}, rm = 0, ra = 0;
    for (uint32_t j = 0; j < nid; j++)
        for (int k = 0; k < 3; k++) cm[k] += mp[j][k] / nid;
    for (uint32_t j = 0; j < m->nanchors; j++)
        for (int k = 0; k < 3; k++) ca[k] += m->anchors[j * 3 + k] / m->nanchors;
    for (uint32_t j = 0; j < nid; j++)
        for (int k = 0; k < 3; k++) rm += (mp[j][k] - cm[k]) * (mp[j][k] - cm[k]) / nid;
    for (uint32_t j = 0; j < m->nanchors; j++)
        for (int k = 0; k < 3; k++) ra += (m->anchors[j * 3 + k] - ca[k]) * (m->anchors[j * 3 + k] - ca[k]) / m->nanchors;
    double sc = ra > 0 ? sqrt(rm / ra) : 1, best = 1e30, R[3][3] = {{0}}, t[3];
    static const int perm[6][3] = {{0, 1, 2}, {0, 2, 1}, {1, 0, 2}, {1, 2, 0}, {2, 0, 1}, {2, 1, 0}};
    for (int pi = 0; pi < 6; pi++)
        for (int sg = 0; sg < 8; sg++) {
            double err = 0;
            for (uint32_t j = 0; j < m->nanchors; j++) {
                const float *a = &m->anchors[j * 3];
                double q[3], dmin = 1e30;
                for (int k = 0; k < 3; k++)
                    q[k] = cm[k] + sc * ((sg >> k & 1) ? -1 : 1) * (a[perm[pi][k]] - ca[perm[pi][k]]);
                for (uint32_t i = 0; i < nid; i++) {
                    double dx = mp[i][0] - q[0], dy = mp[i][1] - q[1], dz = mp[i][2] - q[2], d = dx * dx + dy * dy + dz * dz;
                    if (d < dmin) dmin = d;
                }
                err += dmin;
            }
            if (err < best) {
                best = err;
                memset(R, 0, sizeof R);
                for (int k = 0; k < 3; k++) R[k][perm[pi][k]] = (sg >> k & 1) ? -1 : 1;
            }
        }
    for (int k = 0; k < 3; k++) t[k] = cm[k] - sc * (R[k][0] * ca[0] + R[k][1] * ca[1] + R[k][2] * ca[2]);
    // Then scale and offset refined against each anchor's nearest vertex (the two sets
    // need not cover the same parts, so their spreads only give a first guess).
    double rms = 0;
    for (int iter = 0; iter < 20; iter++) {
        double sa[3] = {0}, sm[3] = {0}, num = 0, den = 0, err = 0;
        double(*ra_)[3] = malloc((size_t)m->nanchors * 24), (*nm)[3] = malloc((size_t)m->nanchors * 24);
        for (uint32_t j = 0; j < m->nanchors; j++) {
            const float *a = &m->anchors[j * 3];
            double q[3], dmin = 1e30;
            uint32_t bi = 0;
            for (int k = 0; k < 3; k++) {
                ra_[j][k] = R[k][0] * a[0] + R[k][1] * a[1] + R[k][2] * a[2];
                q[k] = sc * ra_[j][k] + t[k];
            }
            for (uint32_t i = 0; i < nid; i++) {
                double dx = mp[i][0] - q[0], dy = mp[i][1] - q[1], dz = mp[i][2] - q[2], d = dx * dx + dy * dy + dz * dz;
                if (d < dmin) dmin = d, bi = i;
            }
            err += dmin;
            for (int k = 0; k < 3; k++) nm[j][k] = mp[bi][k], sa[k] += ra_[j][k] / m->nanchors, sm[k] += nm[j][k] / m->nanchors;
        }
        for (uint32_t j = 0; j < m->nanchors; j++)
            for (int k = 0; k < 3; k++) num += (ra_[j][k] - sa[k]) * (nm[j][k] - sm[k]), den += (ra_[j][k] - sa[k]) * (ra_[j][k] - sa[k]);
        free(ra_), free(nm);
        rms = sqrt(err / m->nanchors);
        if (den > 0) sc = num / den;
        for (int k = 0; k < 3; k++) t[k] = sm[k] - sc * sa[k];
    }
    fprintf(stderr, "[metal] hair: %u strip vertices onto %u of the game's, scale %.2f, fit %.3f (%.1f%% of its size)\n",
            m->nverts, nid, sc, rms, 100 * rms / sqrt(rm));
    if (rms > 0.05 * sqrt(rm)) {
        free(ids), free(mp), free(hs);
        return NULL;
    }
    id<MTLBuffer> out = [mtl newBufferWithLength:(NSUInteger)m->nverts * stride options:MTLResourceStorageModeShared];
    uint8_t *o = out.contents;
    if (m->strand) hs->rest = malloc((size_t)m->nverts * 12);
    for (uint32_t v = 0; v < m->nverts; v++) {
        const float *src = &m->verts[v * 8];
        float q[3], n[3];
        for (int k = 0; k < 3; k++) {
            q[k] = (float)(sc * (R[k][0] * src[0] + R[k][1] * src[1] + R[k][2] * src[2]) + t[k]);
            n[k] = (float)(R[k][0] * src[3] + R[k][1] * src[4] + R[k][2] * src[5]);
        }
        uint32_t nearest = 0;
        float dmin = 1e30f;
        for (uint32_t i = 0; i < nid; i++) {
            float dx = mp[i][0] - q[0], dy = mp[i][1] - q[1], dz = mp[i][2] - q[2], d = dx * dx + dy * dy + dz * dz;
            if (d < dmin) dmin = d, nearest = i;
        }
        uint8_t *r = o + (size_t)v * stride;
        memcpy(r, vb + (size_t)ids[nearest] * stride, stride);
        memcpy(r + pe->offset, q, 12);
        if (hs->rest) memcpy(&hs->rest[v * 3], q, 12);
        if (ne) memcpy(r + ne->offset, n, 12);
        memcpy(r + te->offset, &src[6], 8);
    }
    // Strands: each point's colour, and its half-width by the same fit.
    if (m->strand) {
        hs->strand = [mtl newBufferWithLength:(NSUInteger)m->nverts * 16 options:MTLResourceStorageModeShared];
        float *so = hs->strand.contents;
        for (uint32_t v = 0; v < m->nverts; v++) {
            memcpy(&so[v * 4], &m->strand[v * 4], 12);
            so[v * 4 + 3] = (float)(sc * m->strand[v * 4 + 3]);
        }
        hs->npts = m->nverts;
        // The scalp (m->base's triangle centres) by the same fit, for the physics: points on
        // it are pinned, those near it follow the head closely.
        if (m->nbase) {
            hs->scalp = malloc((size_t)m->nbase * 12), hs->nscalp = m->nbase;
            for (uint32_t b = 0; b < m->nbase; b++)
                for (int k = 0; k < 3; k++) {
                    const float *bc = &m->base[b * 3];
                    hs->scalp[b * 3 + k] = (float)(sc * (R[k][0] * bc[0] + R[k][1] * bc[1] + R[k][2] * bc[2]) + t[k]);
                }
        }
    }
    // The game's triangles to keep under the strips: those whose centre is one of m->base,
    // placed by the same fit (the scalp, without the locks the strips replace); and those
    // drawn as the game draws them, one of m->own.
    if (m->nbase) {
        uint32_t *keep = malloc((size_t)ni * 4), nk = 0, *own = malloc((size_t)ni * 4), no = 0;
        float tol = 0.01f * (float)sqrt(rm);
        for (uint32_t tr = 0; tr < count; tr++) {
            float c[3] = {0};
            uint32_t vi[3];
            for (int k = 0; k < 3; k++) {
                vi[k] = is32 ? ((const uint32_t *)ip)[tr * 3 + k] : ((const uint16_t *)ip)[tr * 3 + k];
                const float *pv = (const float *)(vb + (size_t)(base_vertex + (int32_t)vi[k]) * stride + pe->offset);
                for (int j = 0; j < 3; j++) c[j] += pv[j] / 3;
            }
            int hit = 0;
            for (uint32_t b = 0; b < m->nbase + m->nown && !hit; b++) {
                const float *bc = b < m->nbase ? &m->base[b * 3] : &m->own[(b - m->nbase) * 3];
                float d2 = 0;
                for (int k = 0; k < 3; k++) {
                    float q = (float)(sc * (R[k][0] * bc[0] + R[k][1] * bc[1] + R[k][2] * bc[2]) + t[k]) - c[k];
                    d2 += q * q;
                }
                if (d2 < tol * tol) hit = b < m->nbase ? 1 : 2;
            }
            if (hit == 1)
                for (int k = 0; k < 3; k++) keep[nk++] = vi[k];
            if (hit == 2)
                for (int k = 0; k < 3; k++) own[no++] = vi[k];
        }
        if (no) hs->own_ib = [mtl newBufferWithBytes:own length:(NSUInteger)no * 4 options:MTLResourceStorageModeShared];
        hs->nown_idx = no;
        // Their sway: each vertex by how far it is from the scalp, from none for the nearest
        // to all for the farthest (the tips), eased in.
        if (no && hs->scalp && hs->nscalp) {
            uint32_t vmax = 0;
            for (uint32_t i = 0; i < no; i++) vmax = own[i] > vmax ? own[i] : vmax;
            uint32_t nv = vmax + 1;
            float *dist = malloc((size_t)nv * 4), dlo = 1e30f, dhi = 0;
            uint8_t *used = calloc(nv, 1);
            for (uint32_t i = 0; i < no; i++) used[own[i]] = 1;
            for (uint32_t v = 0; v < nv; v++) {
                dist[v] = 0;
                if (!used[v]) continue;
                const float *q = (const float *)(vb + (size_t)(base_vertex + (int32_t)v) * stride + pe->offset);
                float d = 1e30f;
                for (uint32_t j = 0; j < hs->nscalp; j++) {
                    const float *sc3 = &hs->scalp[j * 3];
                    float dx = q[0] - sc3[0], dy = q[1] - sc3[1], dz = q[2] - sc3[2], d2 = dx * dx + dy * dy + dz * dz;
                    if (d2 < d) d = d2;
                }
                dist[v] = sqrtf(d), dlo = fminf(dlo, dist[v]), dhi = fmaxf(dhi, dist[v]);
            }
            hs->own_vb = [mtl newBufferWithBytes:vb + (size_t)base_vertex * stride length:(NSUInteger)nv * stride
                                         options:MTLResourceStorageModeShared];
            hs->sway_buf = [mtl newBufferWithLength:16 + (NSUInteger)nv * 4 options:MTLResourceStorageModeShared];
            memset(hs->sway_buf.contents, 0, 16);
            float *w = (float *)hs->sway_buf.contents + 4;
            for (uint32_t v = 0; v < nv; v++) {
                float x = used[v] && dhi > dlo ? (dist[v] - dlo) / (dhi - dlo) : 0;
                x = fminf(fmaxf((x - 0.1f) / 0.9f, 0), 1);
                w[v] = x * x * (3 - 2 * x);
            }
            hs->sway_st = [mtl newBufferWithLength:80 options:MTLResourceStorageModeShared];
            memset(hs->sway_st.contents, 0, hs->sway_st.length);
            free(dist), free(used);
        }
        free(own);
        hs->nbase_idx = nk;
        hs->base_ib = [mtl newBufferWithBytes:keep length:(NSUInteger)(nk ? nk : 1) * 4
                                      options:MTLResourceStorageModeShared];
        // Under strands, the base pulled 4 mm in along its normals: its hard edges and painted
        // locks lie inside the strands, which cover them, instead of next to them.
        if (m->strand && ne && nk) {
            uint32_t vmax = 0;
            for (uint32_t i = 0; i < nk; i++) vmax = keep[i] > vmax ? keep[i] : vmax;
            hs->base_vb = [mtl newBufferWithBytes:vb + (size_t)base_vertex * stride length:(NSUInteger)(vmax + 1) * stride
                                          options:MTLResourceStorageModeShared];
            uint8_t *bo = hs->base_vb.contents;
            float pull = (float)(0.004 * sc);
            for (uint32_t i = 0; i < nk; i++) {
                const uint8_t *src = vb + (size_t)(base_vertex + (int32_t)keep[i]) * stride;
                const float *q = (const float *)(src + pe->offset), *n = (const float *)(src + ne->offset);
                float *p = (float *)(bo + (size_t)keep[i] * stride + pe->offset);
                float l = sqrtf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
                if (l < 1e-6f) continue;
                for (int k = 0; k < 3; k++) p[k] = q[k] - n[k] / l * pull;
            }
        }
        free(keep);
        fprintf(stderr, "[metal] hair: %u of the game's %u triangles kept under the strips, %u drawn as its own\n", nk / 3,
                count, no / 3);
    }
    free(ids), free(mp);
    hs->vb = out, hs->nidx = m->nidx, hs->tex = m->tex, hs->base_tex = m->base_color;
    hs->ib = [mtl newBufferWithBytes:m->idx length:(NSUInteger)m->nidx * 4 options:MTLResourceStorageModeShared];
    hair_swaps[kd] = [NSValue valueWithPointer:hs];
    la_put(&hair_la, &key, sizeof key, hs);
    return hs;
}

// --- lightmaps --------------------------------------------------------------------
//
// The map's baked light: each surface reads its own rectangle of a shared lightmap page,
// low resolution and packed edge to edge, so bilinear filtering shows the texels as
// blocks and steps. With BL_LIGHTMAP_SMOOTH (default on) the shaders read it with a cubic
// (Catmull-Rom, d3d9_shader.c bl_lightmap) whose reads stay inside the surface's rectangle.
// The rectangles come from the draws: a sampler reading a one-level 32-bit texture with
// the vertices' TEXCOORD1 as it is (copied through by the vertex shader) reads a page, as
// does one reading TEXCOORD1 plus a multiple of TEXCOORD2 (bump-mapped surfaces: their
// flat lightmap and one per bump direction side by side, TEXCOORD2 apart),
// the triangles joined by shared lightmap coordinates are one surface, and the bounds
// of those coordinates its rectangle. Each range of static buffers is read once, and so
// is each set of coordinates drawn from dynamic ones (Source builds some of the world in
// a dynamic buffer every frame, somewhere new each time); every texel of the rectangle notes it (x0, y0, x1, y1 in texels, in an RGBA16Uint
// texture the size of the page; 0 where no surface is known yet, or two disagree).
struct lightmap_page {
    uint32_t w, h;
    uint16_t *rects;            // 4 per texel
    id<MTLTexture> gpu;
    uint32_t dirty[4];          // rows and columns changed since the upload: x0, y0, x1, y1
    NSMutableSet<NSData *> *ranges;  // draws already read (emptied at LIGHTMAP_MAX_RANGES; see lightmap_read_la)
    // The lighting rebake (BL_REBAKE), for the map rb_gen counts (bl_rebake_gen):
    int rb_gen;
    struct lightmap_surf *surfs;  // surfaces seen, not yet matched to the map's faces
    int nsurfs, capsurfs;
    struct lightmap_match *matches;  // matched, the first nfilled of them in rb_page
    int nmatches, capmatches, nfilled;
    uint8_t *matched;           // by face: matched already
    uint16_t *rb_rects;         // 4 per texel: a rebaked face's rectangle (x0 + 0x8000), else 0
    id<MTLTexture> rb_gpu;      // rects, with rb_rects over them
    int rb_mode;                // rebake_mode() when the page was started for it
    int rb_scale;               // rb_page's size over the page's
    id<MTLTexture> rb_page;     // the rebaked light, linear (RGB9E5), rb_scale times the size
    id<MTLTexture> rb_old;      // the map's own steady light as the game encodes it, linear
    id<MTLTexture> rb_dir;      // the bake's shares of the three bump directions; nil: none
    uint32_t rb_dirty[4];       // as dirty, for rb_gpu
};
#define LIGHTMAP_MAX_RANGES 65536
static unsigned long lightmap_npages;  // pages made (each in its texture's obj lightmap)
// In front of the pages' ranges for static draws, by page and key: cleared whenever a
// page's ranges are emptied or a page goes.
static struct lookaside lightmap_read_la;
static uint32_t lightmap_surfaces, lightmap_clashes;  // surfaces that noted a new texel
static uint32_t lightmap_reads;  // draws whose coordinates were read
static int lightmap_missed;  // the draw reads a page with a sampler bl_lightmap does not (BL_DRAW_DUMP=lightmap)

// The page of `t`, NULL if it is none.
static struct lightmap_page *lightmap_page_of(struct obj *t) { return t->lightmap; }

// Debugging: draws that read a known page plain, logged once per pair of shaders.
static void lightmap_note_missed(struct d3d_state *s)
{
    lightmap_missed = 0;
    if (!lightmap_npages || !s->ps) return;
    BLShader *ps = shader_of(s->ps);
    for (int i = 0; i < 8; i++)
        if ((ps->info.sampler_mask & (1u << i)) && s->texture[i] && !(lightmap_draw && (lightmap_stages >> i & 1)) &&
            lightmap_page_of(s->texture[i]))
            lightmap_missed = 1;
    static uint32_t seen[64][2];
    static int nseen;
    if (!lightmap_missed || nseen == 64) return;
    uint32_t vg = s->vs ? s->vs->guest : 0, pg = s->ps->guest;
    for (int i = 0; i < nseen; i++)
        if (seen[i][0] == vg && seen[i][1] == pg) return;
    seen[nseen][0] = vg, seen[nseen][1] = pg, nseen++;
    fprintf(stderr, "[metal] lightmap read plain: frame %lu draw %lu vs %#x ps %#x\n", frames, draws + 1, vg, pg);
}

static void lightmap_forget(struct obj *o)
{
    struct lightmap_page *p = o->lightmap;
    if (!p) return;
    o->lightmap = NULL, lightmap_npages--;
    la_clear(&lightmap_read_la);
    if (lightmap_draw == p) lightmap_draw = NULL;
    free(p->rects), free(p->surfs), free(p->matches), free(p->matched), free(p->rb_rects);
    p->gpu = nil, p->ranges = nil, p->rb_gpu = nil, p->rb_page = nil, p->rb_old = nil, p->rb_dir = nil;
    free(p);
}

static id<MTLTexture> lightmap_rects(struct lightmap_page *p)
{
    if (!p->gpu) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Uint
                                                                                     width:p->w height:p->h mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        p->gpu = [mtl newTextureWithDescriptor:d];
        p->dirty[0] = p->dirty[1] = 0, p->dirty[2] = p->w, p->dirty[3] = p->h;
    }
    if (p->dirty[2] > p->dirty[0]) {
        uint32_t x = p->dirty[0], y = p->dirty[1], w = p->dirty[2] - x, h = p->dirty[3] - y;
        [p->gpu replaceRegion:MTLRegionMake2D(x, y, w, h) mipmapLevel:0
                    withBytes:p->rects + ((size_t)y * p->w + x) * 4 bytesPerRow:(NSUInteger)p->w * 8];
        p->dirty[0] = p->w, p->dirty[1] = p->h, p->dirty[2] = p->dirty[3] = 0;
    }
    return p->gpu;
}

static void lightmap_dirty(uint32_t d[4], int x0, int y0, int x1, int y1)
{
    if ((uint32_t)x0 < d[0]) d[0] = (uint32_t)x0;
    if ((uint32_t)y0 < d[1]) d[1] = (uint32_t)y0;
    if ((uint32_t)x1 > d[2]) d[2] = (uint32_t)x1;
    if ((uint32_t)y1 > d[3]) d[3] = (uint32_t)y1;
}

// --- the lighting rebake in the game ------------------------------------------------
//
// With the Rebaked Lighting option (BL_REBAKE; Visual tab), the map baked again ahead of time
// and shipped (lm_bake.h: finer, with soft ray-traced shadows, bounced light and the sky;
// never baked in the game, and a map with none keeps its own) takes the place of the
// game's own steady light, surface by surface. Each surface lightmap_for finds is noted with
// three of its corners (their positions and lightmap coordinates) and matched to the map
// face it was made from: one that has those corners (a displacement's: its points), and
// whose lightmap, placed where the coordinates say, sits on whole texels of the page. Its
// rectangle, in a copy of the rectangles texture, is marked (x0 + 0x8000) so the shader
// reads it rebaked (d3d9_shader.c bl_lightmap_rebaked), all in linear light: the bake
// (rb_page, the bake's scale times the page's size, texel for texel as lm_bake.h lays it
// out; a bump-mapped face's copies each their own direction's light), plus the game's page
// decoded less the map's own steady samples as the game encodes them (rb_old, the page's
// size), so what the game adds as it runs stays: lights that switch or flicker (their light
// styles, which the bake leaves out) and dynamic lights (the asylum's green neon). Then
// encoded as the game encodes its pages. The bake's light is also split between the three
// bump directions (rb_dir, half its scale), so the Chord bumps catch all of it.
//
// With HDR alone, the same keeps the map's own light past white: rb_page holds its own
// samples, unclamped, at the page's size, so lit surfaces near lamps give the tone map
// real highlights where the game's pages clip.
struct lightmap_surf {
    uint16_t rect[4];       // copy 0, in texels
    int16_t sx, sy;         // to the next copy (bump-mapped), in texels
    int copies;
    float pos[3][3], uv[3][2];
};
struct lightmap_match { int face, rx, ry, sx, sy, copies; };

static const struct bl_rebake *rebake_now;  // the open map's bake, once done (this frame's)
// The light the pages take: the option, and 2 with the live lamps (the bake's light less theirs).
static int rebake_mode(void)
{
    return env_rebake + 2 * (env_rebake && lamps_live(rebake_now));
}
static int rebake_gen_now;
static unsigned long rebake_frame = ~0ul;
static long rebake_budget;                // luxels left to fill this frame
static uint32_t rebake_faces, rebake_disps, rebake_missed;  // faces filled (displacements), surfaces matched to none
// Why surfaces matched none, by the furthest a candidate face got: no face has the first
// corner, none has all three, the copies disagree, not on whole texels, off the page.
static uint32_t rebake_why[5];
static int rebake_told;  // unmatched surfaces logged in full
// The map's corners (a displacement's points), to the faces that have them: (position key,
// face, point), sorted; point: into world->dverts, or -1 for a face's corner.
struct rebake_vert { uint64_t key; int face, dv; };
static struct rebake_vert *rebake_verts;
static int nrebake_verts, rebake_verts_for = -1;
static id<MTLTexture> rebake_no_dir;  // 1x1: no bump directions known

static uint64_t rebake_key(const float p[3])
{
    uint64_t k = 0;
    for (int i = 0; i < 3; i++) k = k << 21 | ((uint64_t)lroundf(p[i] * 8.0f) & 0x1fffff);
    return k;
}
static int rebake_vert_cmp(const void *a, const void *b)
{
    uint64_t x = ((const struct rebake_vert *)a)->key, y = ((const struct rebake_vert *)b)->key;
    return x < y ? -1 : x > y;
}
// The bake in use: the map's, with the option on.
static const struct bl_bake *rebake_bake(const struct bl_rebake *rb) { return env_rebake ? rb->bake : NULL; }
static int rebake_face_ok(const struct bl_rebake *rb, int fi)
{
    const struct bl_bake *bk = rebake_bake(rb);
    const struct bl_bsp_face *f = &rb->world->faces[fi];
    return f->lightofs >= 0 && f->nstyles > 0 && (!bk || bk->faces[fi].offset >= 0);
}
static void rebake_index(const struct bl_rebake *rb)
{
    int key = rb->gen * 2 + (rebake_bake(rb) != NULL);
    if (rebake_verts_for == key) return;
    const struct bl_bsp_world *w = rb->world;
    free(rebake_verts);
    nrebake_verts = 0;
    for (int i = 0; i < w->nfaces; i++)
        if (rebake_face_ok(rb, i)) nrebake_verts += w->faces[i].dside ? w->faces[i].dside * w->faces[i].dside : w->faces[i].count;
    rebake_verts = malloc(sizeof *rebake_verts * (nrebake_verts ? nrebake_verts : 1));
    int n = 0;
    for (int i = 0; i < w->nfaces; i++) {
        if (!rebake_face_ok(rb, i)) continue;
        const struct bl_bsp_face *f = &w->faces[i];
        if (f->dside)
            for (int c = 0; c < f->dside * f->dside; c++)
                rebake_verts[n++] = (struct rebake_vert){rebake_key(w->dverts[f->dfirst + c].pos), i, f->dfirst + c};
        else
            for (int c = 0; c < f->count; c++)
                rebake_verts[n++] = (struct rebake_vert){rebake_key(w->verts[w->index[f->first + c]]), i, -1};
    }
    qsort(rebake_verts, (size_t)n, sizeof *rebake_verts, rebake_vert_cmp);
    nrebake_verts = n;
    rebake_verts_for = key;
}

// The face's luxel coordinates (from its lightmap's corner) of point q, one of its corners
// (a brush entity's in its own space, as it is drawn) or (dv >= 0) a displacement's point.
static void rebake_lux(const struct bl_bsp_world *w, const struct bl_bsp_face *f, int dv, const float q[3], float out[2])
{
    if (dv >= 0) {
        out[0] = w->dverts[dv].lux[0], out[1] = w->dverts[dv].lux[1];
        return;
    }
    const struct bl_bsp_texinfo *ti = &w->texinfo[f->texinfo];
    for (int a = 0; a < 2; a++) {
        const float *v = ti->lm[a];
        out[a] = v[0] * q[0] + v[1] * q[1] + v[2] * q[2] + v[3] - (float)f->mins[a];
    }
}

// Face fi's point at key k: a displacement's (into world->dverts), -1 a corner, -2 none.
static int rebake_point(const struct bl_bsp_world *w, int fi, uint64_t k)
{
    const struct bl_bsp_face *f = &w->faces[fi];
    if (f->dside) {
        for (int c = 0; c < f->dside * f->dside; c++)
            if (rebake_key(w->dverts[f->dfirst + c].pos) == k) return f->dfirst + c;
        return -2;
    }
    for (int v = 0; v < f->count; v++)
        if (rebake_key(w->verts[w->index[f->first + v]]) == k) return -1;
    return -2;
}

static int rebake_match(const struct bl_rebake *rb, const struct lightmap_page *p, const struct lightmap_surf *sf,
                        struct lightmap_match *out)
{
    const struct bl_bsp_world *w = rb->world;
    uint64_t k[3] = {rebake_key(sf->pos[0]), rebake_key(sf->pos[1]), rebake_key(sf->pos[2])};
    int lo = 0, hi = nrebake_verts;
    while (lo < hi) {
        int m = (lo + hi) / 2;
        if (rebake_verts[m].key < k[0]) lo = m + 1;
        else hi = m;
    }
    int why = 0;
    for (int j = lo; j < nrebake_verts && rebake_verts[j].key == k[0]; j++) {
        int fi = rebake_verts[j].face, dv[3] = {rebake_verts[j].dv, -2, -2};
        const struct bl_bsp_face *f = &w->faces[fi];
        dv[1] = rebake_point(w, fi, k[1]), dv[2] = dv[1] == -2 ? -2 : rebake_point(w, fi, k[2]);
        if (dv[2] == -2) {
            why = why > 1 ? why : 1;
            continue;
        }
        // The page holds the bump directions' copies only where the material is bump-mapped,
        // though the map has them for every bump-mapped face.
        if (sf->copies == 4 && !f->bumped) {
            why = why > 2 ? why : 2;
            continue;
        }
        // Where its lightmap sits on the page: the same whole texel from every corner.
        float r[3][2];
        for (int c = 0; c < 3; c++) {
            float l[2];
            rebake_lux(w, f, dv[c], sf->pos[c], l);
            for (int a = 0; a < 2; a++) r[c][a] = sf->uv[c][a] * (float)(a ? p->h : p->w) - l[a] - 0.5f;
        }
        int rx = (int)lroundf(r[0][0]), ry = (int)lroundf(r[0][1]), ok = 1;
        for (int c = 0; c < 3; c++) ok &= fabsf(r[c][0] - (float)rx) < 0.05f && fabsf(r[c][1] - (float)ry) < 0.05f;
        if (!ok) {
            if (env_rebake && why < 3 && rebake_told < 4) {
                rebake_told++;
                fprintf(stderr, "[metal] rebake: surface at %.2f %.2f %.2f (texel %.3f %.3f) on face %d%s: off whole texels by"
                                " %.3f %.3f, %.3f %.3f, %.3f %.3f\n",
                        sf->pos[0][0], sf->pos[0][1], sf->pos[0][2], sf->uv[0][0] * p->w, sf->uv[0][1] * p->h, fi,
                        f->dside ? " (a displacement)" : "", r[0][0], r[0][1], r[1][0], r[1][1], r[2][0], r[2][1]);
            }
            why = why > 3 ? why : 3;
            continue;
        }
        int sx = sf->sx, sy = sf->sy, n = sf->copies - 1, w0 = f->size[0] + 1, h0 = f->size[1] + 1;
        if (rx < 0 || ry < 0 || rx + n * sx < 0 || ry + n * sy < 0 || rx + n * sx + w0 > (int)p->w ||
            ry + n * sy + h0 > (int)p->h || rx + w0 > (int)p->w || ry + h0 > (int)p->h) {
            why = 4;
            continue;
        }
        *out = (struct lightmap_match){fi, rx, ry, sx, sy, sf->copies};
        return 1;
    }
    if (env_rebake && !why && rebake_told < 4) {
        rebake_told++;
        fprintf(stderr, "[metal] rebake: surface at %.3f %.3f %.3f, %.3f %.3f %.3f: no face has that corner\n",
                sf->pos[0][0], sf->pos[0][1], sf->pos[0][2], sf->pos[1][0], sf->pos[1][1], sf->pos[1][2]);
    }
    rebake_why[why]++;
    return 0;
}

// Linear light as the game's pages have it, measured: each channel to its byte by gamma
// 2.2 and twice overbright, from 1/1024ths clamped at 4091 (so no byte past 239), and back.
static float rebake_game(float lin)
{
    float i = fminf(fmaxf(roundf(lin * 1024.0f), 0.0f), 4091.0f);
    float b = roundf(127.5f * powf(i / 1024.0f, 1.0f / 2.2f));
    return powf(b / 127.5f, 2.2f);
}

static id<MTLTexture> rebake_texture(MTLPixelFormat fmt, uint32_t w, uint32_t h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    return [mtl newTextureWithDescriptor:d];
}

// The face's steady samples (style 0) of sample set k into lin (n0 of them), or 0 where it
// has none.
static void rebake_steady(const struct bl_bsp_world *w, const struct bl_bsp_face *f, int k, int n0, float (*lin)[3])
{
    int s0 = -1;
    for (int s = 0; s < f->nstyles && s0 < 0; s++)
        if (f->styles[s] == 0) s0 = s;
    for (int i = 0; i < n0; i++) {
        if (s0 < 0) lin[i][0] = lin[i][1] = lin[i][2] = 0.0f;
        else bl_bake_rgbe(w->lighting + 4 * ((size_t)f->lightofs + (size_t)(s0 * (f->bumped ? 4 : 1) + k) * n0 + i), lin[i]);
    }
}

static void rebake_fill(struct lightmap_page *p, const struct bl_rebake *rb, const struct lightmap_match *m)
{
    const struct bl_bake *bk = rebake_bake(rb);
    const struct bl_bsp_face *f = &rb->world->faces[m->face];
    int w0 = f->size[0] + 1, h0 = f->size[1] + 1, n0 = w0 * h0, sc = bk ? bk->scale : 1, ds = sc / 2 > 1 ? sc / 2 : 1;
    const struct bl_bake_face *bf = bk ? &bk->faces[m->face] : NULL;
    uint32_t(*light)[4] = !bk ? NULL : rebake_mode() & 2 ? bk->bounce : bk->light;
    if (bf && (bf->w != w0 * sc || bf->h != h0 * sc)) return;
    if (!p->rb_page || p->rb_scale != sc) {
        p->rb_page = rebake_texture(MTLPixelFormatRGB9E5Float, p->w * sc, p->h * sc);
        p->rb_old = rebake_texture(MTLPixelFormatRGBA16Float, p->w, p->h);
        p->rb_dir = bk ? rebake_texture(MTLPixelFormatRGBA8Unorm, p->w * ds, p->h * ds) : nil;
        p->rb_scale = sc;
    }
    if (!p->rb_rects) {
        p->rb_rects = calloc((size_t)p->w * p->h * 4, sizeof *p->rb_rects);
        p->rb_dirty[0] = p->rb_dirty[1] = 0, p->rb_dirty[2] = p->w, p->rb_dirty[3] = p->h;
    }
    float (*lin)[3] = malloc(sizeof *lin * (size_t)n0);
    uint32_t *hi = malloc(sizeof *hi * (size_t)n0 * sc * sc);
    __fp16 *lo = malloc(sizeof *lo * 4 * (size_t)n0);
    uint8_t *dir = bk ? malloc((size_t)n0 * ds * ds * 4) : NULL;
    // The bump directions' shares, the same for every copy: each a block of the bake's
    // luxels, by their brightness.
    if (dir)
        for (int y = 0; y < h0 * ds; y++)
            for (int x = 0; x < w0 * ds; x++) {
                float l[3] = {0, 0, 0}, sum = 0.0f;
                int b = sc / ds;
                for (int yy = y * b; yy < y * b + b; yy++)
                    for (int xx = x * b; xx < x * b + b; xx++)
                        for (int d = 0; d < 3; d++) {
                            float c[3];
                            bl_bake_unpack(light[bf->offset + yy * bf->w + xx][1 + d], c);
                            l[d] += 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
                        }
                sum = l[0] + l[1] + l[2];
                uint8_t *o = dir + 4 * ((size_t)y * w0 * ds + x);
                for (int d = 0; d < 3; d++) o[d] = sum > 1e-5f ? (uint8_t)lroundf(255.0f * l[d] / sum) : 85;
                o[3] = sum > 1e-5f ? 255 : 0;
            }
    for (int c = 0; c < m->copies; c++) {
        int x0 = m->rx + c * m->sx, y0 = m->ry + c * m->sy, k = f->bumped ? c : 0;
        rebake_steady(rb->world, f, k, n0, lin);
        for (int i = 0; i < n0; i++) {
            for (int ch = 0; ch < 3; ch++) lo[4 * i + ch] = (__fp16)rebake_game(lin[i][ch]);
            lo[4 * i + 3] = 1;
            if (!bk) hi[i] = bl_bake_pack(lin[i]);
        }
        if (bk)
            for (int i = 0; i < n0 * sc * sc; i++) hi[i] = light[bf->offset + i][k];
        [p->rb_page replaceRegion:MTLRegionMake2D((NSUInteger)x0 * sc, (NSUInteger)y0 * sc, (NSUInteger)w0 * sc,
                                                  (NSUInteger)h0 * sc)
                      mipmapLevel:0
                        withBytes:hi
                      bytesPerRow:(NSUInteger)w0 * sc * 4];
        [p->rb_old replaceRegion:MTLRegionMake2D((NSUInteger)x0, (NSUInteger)y0, (NSUInteger)w0, (NSUInteger)h0)
                     mipmapLevel:0
                       withBytes:lo
                     bytesPerRow:(NSUInteger)w0 * 8];
        if (dir)
            [p->rb_dir replaceRegion:MTLRegionMake2D((NSUInteger)x0 * ds, (NSUInteger)y0 * ds, (NSUInteger)w0 * ds,
                                                     (NSUInteger)h0 * ds)
                         mipmapLevel:0
                           withBytes:dir
                         bytesPerRow:(NSUInteger)w0 * ds * 4];
        uint16_t r[4] = {(uint16_t)(x0 + 0x8000), (uint16_t)y0, (uint16_t)(x0 + w0), (uint16_t)(y0 + h0)};
        for (int y = y0; y < y0 + h0; y++)
            for (int x = x0; x < x0 + w0; x++) memcpy(p->rb_rects + ((size_t)y * p->w + x) * 4, r, sizeof r);
        lightmap_dirty(p->rb_dirty, x0, y0, x0 + w0, y0 + h0);
        rebake_budget -= (long)n0 * sc * sc;
    }
    free(lin), free(hi), free(lo), free(dir);
    rebake_faces++;
    if (f->dside) rebake_disps++;
}

// Starts a page over for a map (another, or the first with the rebake on, or the option
// changed): its rectangles are found again as it is drawn, so its surfaces are noted for
// the rebake.
static void lightmap_rebake_reset(struct lightmap_page *p, int gen)
{
    p->rb_gen = gen, p->rb_mode = rebake_mode();
    p->nsurfs = p->nmatches = p->nfilled = 0;
    free(p->matched), p->matched = NULL;
    memset(p->rects, 0, (size_t)p->w * p->h * 4 * sizeof *p->rects);
    if (p->rb_rects) memset(p->rb_rects, 0, (size_t)p->w * p->h * 4 * sizeof *p->rb_rects);
    p->rb_page = p->rb_old = p->rb_dir = nil, p->rb_scale = 0;
    [p->ranges removeAllObjects], la_clear(&lightmap_read_la);
    lightmap_dirty(p->dirty, 0, 0, (int)p->w, (int)p->h);
    lightmap_dirty(p->rb_dirty, 0, 0, (int)p->w, (int)p->h);
}

// For lightmap_for, with the rebake or HDR on: matches the surfaces noted so far, once the
// bake is done, and fills in what it can this frame. Returns whether to note surfaces.
static int lightmap_rebake_begin(struct lightmap_page *p, struct obj *tex)
{
    (void)tex;
    effect_settings();
    if (!env_rebake && !env_hdr) return 0;
    if (rebake_frame != frames) {
        rebake_frame = frames;
        rebake_now = bl_rebake_get(1, env_rebake), rebake_gen_now = bl_rebake_gen();
        rebake_budget = 1 << 18;
    }
    if (p->rb_gen != rebake_gen_now || p->rb_mode != rebake_mode()) lightmap_rebake_reset(p, rebake_gen_now);
    const struct bl_rebake *rb = rebake_now;
    // no bake shipped for this map: the game's own lightmaps, as they are (with HDR on, its
    // own samples still go in at full range)
    if (rb && rb->gen == p->rb_gen && env_rebake && !rb->bake && !env_hdr) return 0;
    if (!rb || rb->gen != p->rb_gen || (!p->nsurfs && p->nfilled == p->nmatches)) return 1;
    rebake_index(rb);
    if (!p->matched) p->matched = calloc((size_t)rb->world->nfaces, 1);
    for (int i = 0; i < p->nsurfs; i++) {
        struct lightmap_match m;
        if (!rebake_match(rb, p, &p->surfs[i], &m)) {
            rebake_missed++;
            continue;
        }
        if (p->matched[m.face]) continue;
        p->matched[m.face] = 1;
        if (p->nmatches == p->capmatches)
            p->capmatches = p->capmatches ? p->capmatches * 2 : 256,
            p->matches = realloc(p->matches, sizeof *p->matches * (size_t)p->capmatches);
        p->matches[p->nmatches++] = m;
    }
    p->nsurfs = 0;
    while (p->nfilled < p->nmatches && rebake_budget > 0) rebake_fill(p, rb, &p->matches[p->nfilled++]);
    return 1;
}

static void lightmap_rebake_note(struct lightmap_page *p, const uint16_t rect[4], int sx, int sy, int copies,
                                 const float (*pos)[3], const float (*uv)[2], const uint32_t corner[3])
{
    if (p->nsurfs == p->capsurfs) {
        p->capsurfs = p->capsurfs ? p->capsurfs * 2 : 256;
        p->surfs = realloc(p->surfs, sizeof *p->surfs * (size_t)p->capsurfs);
    }
    struct lightmap_surf *sf = &p->surfs[p->nsurfs++];
    memcpy(sf->rect, rect, sizeof sf->rect);
    sf->sx = (int16_t)sx, sf->sy = (int16_t)sy, sf->copies = copies;
    for (int c = 0; c < 3; c++) memcpy(sf->pos[c], pos[corner[c]], sizeof sf->pos[c]), memcpy(sf->uv[c], uv[corner[c]], 8);
}

// 0: the page as the game has it; 1: rebaked; 2: rebaked, past white (HDR).
static int lightmap_rebaked(struct lightmap_page *p)
{
    if (!(env_rebake || env_hdr) || !p->nfilled || p->rb_gen != rebake_gen_now || p->rb_mode != rebake_mode() || !p->rb_page)
        return 0;
    return env_hdr ? 2 : 1;
}

// The rebaked light, the old, and the bump directions' shares (rebake_no_dir: none).
static id<MTLTexture> lightmap_rebake_page(struct lightmap_page *p, int which)
{
    if (which == 0) return p->rb_page;
    if (which == 1) return p->rb_old;
    if (p->rb_dir) return p->rb_dir;
    if (!rebake_no_dir) {
        rebake_no_dir = rebake_texture(MTLPixelFormatRGBA8Unorm, 1, 1);
        uint8_t z[4] = {0};
        [rebake_no_dir replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:z bytesPerRow:4];
    }
    return rebake_no_dir;
}

static id<MTLTexture> lightmap_rebake_rects(struct lightmap_page *p)
{
    lightmap_rects(p);
    if (!p->rb_gpu) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Uint
                                                                                     width:p->w height:p->h mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        p->rb_gpu = [mtl newTextureWithDescriptor:d];
        p->rb_dirty[0] = p->rb_dirty[1] = 0, p->rb_dirty[2] = p->w, p->rb_dirty[3] = p->h;
    }
    if (p->rb_dirty[2] > p->rb_dirty[0]) {
        uint32_t x0 = p->rb_dirty[0], y0 = p->rb_dirty[1], w = p->rb_dirty[2] - x0, h = p->rb_dirty[3] - y0;
        uint16_t *t = malloc((size_t)w * h * 8);
        for (uint32_t y = 0; y < h; y++)
            for (uint32_t x = 0; x < w; x++) {
                size_t i = ((size_t)(y0 + y) * p->w + x0 + x) * 4;
                memcpy(t + ((size_t)y * w + x) * 4, p->rb_rects[i + 2] ? p->rb_rects + i : p->rects + i, 8);
            }
        [p->rb_gpu replaceRegion:MTLRegionMake2D(x0, y0, w, h) mipmapLevel:0 withBytes:t bytesPerRow:(NSUInteger)w * 8];
        free(t);
        p->rb_dirty[0] = p->w, p->rb_dirty[1] = p->h, p->rb_dirty[2] = p->rb_dirty[3] = 0;
    }
    return p->rb_gpu;
}

// A vertex shader's input with this TEXCOORD index, or -1.
static int texcoord_input(BLShader *sh, int index)
{
    for (int i = 0; i < 16; i++)
        if ((sh->info.input_mask & (1u << i)) && sh->info.input_usage[i] == 5 && sh->info.input_index[i] == index)
            return i;
    return -1;
}

static int lightmap_reg(BLShader *sh, int n)
{
    if (!sh->lm_known) {
        for (int i = 0; i < 8; i++)
            sh->lm_reg[i] = (int8_t)(sh->info.pixel ? d3d_shader_sample_coord(sh->code, i)
                                                    : d3d_shader_lightmap_coord(sh->code, i, texcoord_input(sh, 1),
                                                                                texcoord_input(sh, 2)));
        sh->lm_known = 1;
    }
    return sh->lm_reg[n];
}

static uint64_t lightmap_uv_key(const float *uv)
{
    uint32_t u, v;
    memcpy(&u, &uv[0], 4), memcpy(&v, &uv[1], 4);
    return (uint64_t)u << 32 | v;
}
static int lightmap_corner_cmp(const void *a, const void *b)
{
    uint64_t x = ((const uint64_t *)a)[0], y = ((const uint64_t *)b)[0];
    return x < y ? -1 : x > y;
}
static uint32_t lightmap_root(uint32_t *up, uint32_t i)
{
    while (up[i] != i) i = up[i] = up[up[i]];
    return i;
}

static struct lightmap_page *lightmap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                          uint32_t count, int32_t base_vertex)
{
    if (!env_lightmap_smooth || (long)frames < env_lightmap_at || !s->vs || !s->ps || !s->indices || !count) return NULL;
    BLShader *vs = shader_of(s->vs), *ps = shader_of(s->ps);
    if (!vs->code || !ps->code) return NULL;
    // TEXCOORD1 the lightmap coordinates, TEXCOORD2 (bump-mapped) the step to the next of
    // the surface's copies side by side on the page.
    int uv_el = -1, off_el = -1;
    for (int i = 0; i < nel; i++)
        if (el[i].usage == 5 && el[i].type == 1 && (el[i].index == 1 || el[i].index == 2))  // FLOAT2
            *(el[i].index == 1 ? &uv_el : &off_el) = i;
    if (uv_el < 0 || texcoord_input(vs, 1) < 0) return NULL;
    struct obj *tex = NULL;
    uint32_t stages = 0;
    int bumped = 0;
    for (int i = 0; i < 8; i++) {
        struct obj *t = s->texture[i];
        if (!(ps->info.sampler_mask & (1u << i)) || !t || t->type != OBJ_TEXTURE || t->levels != 1 || t->format != 21 ||
            (t->usage & 1) || !t->subs || !t->subs[0] || (ps->info.major == 1 && (s->tss[i][24] & 256)) ||
            (tex && t != tex))
            continue;
        int tk = lightmap_reg(ps, i), kind = tk >= 0 && tk < 8 ? lightmap_reg(vs, tk) : 0;
        if (!kind || (kind == 2 && off_el < 0)) continue;
        tex = t, stages |= 1u << i, bumped |= kind == 2;
    }
    if (!stages) return NULL;
    struct lightmap_page *p = lightmap_page_of(tex);
    if (!p) {
        p = calloc(1, sizeof *p);
        p->w = tex->width, p->h = tex->height;
        p->rects = calloc((size_t)p->w * p->h * 4, sizeof *p->rects);
        p->dirty[0] = p->w, p->dirty[1] = p->h;
        p->rb_dirty[0] = p->w, p->rb_dirty[1] = p->h;
        p->rb_gen = -1;
        p->ranges = [NSMutableSet new];
        tex->lightmap = p, lightmap_npages++;
    }
    lightmap_stages = stages;
    int rec = lightmap_rebake_begin(p, tex);

    // This range read already?
    int b = el[uv_el].stream;
    struct obj *v = s->stream[b], *ibo = s->indices;
    uint32_t stride = s->stream_stride[b];
    if (!v || !v->mem || !stride || !ibo->mem) return p;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if ((uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return p;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
#define IDX(i) (is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i])
    struct {
        uint64_t vb, ib;  // the buffers' serials
        uint32_t off, stride, rewrites, start, count, sample[8];
        int32_t base, bumped;
    } key;
    memset(&key, 0, sizeof key);  // padding too: the key is compared as bytes
    key.vb = v->serial, key.ib = ibo->serial, key.off = s->stream_offset[b] + el[uv_el].offset, key.stride = stride;
    key.rewrites = (uint32_t)v->rewrites, key.start = start, key.count = count, key.base = base_vertex;
    key.bumped = bumped;
    // The step to the copies, read with the coordinates (same stream: Source's world vertices).
    int step = bumped && el[off_el].stream == b ? (int)el[off_el].offset - (int)el[uv_el].offset : 0;
    if (bumped && !step) return p;
    // The rebake matches surfaces to the map's faces by their corners' positions.
    int pos_off = 0;
    if (rec) {
        rec = 0;
        for (int i = 0; i < nel && !rec; i++)
            if (el[i].usage == 0 && el[i].index == 0 && el[i].type == 2 && el[i].stream == b)  // FLOAT3
                rec = 1, pos_off = (int)el[i].offset - (int)el[uv_el].offset;
    }
    // Dynamic buffers are known by the coordinates read from them instead (below).
    int dynamic = (v->usage & 0x200) || v->rewrites >= 8 || (ibo->usage & 0x200);  // D3DUSAGE_DYNAMIC
    NSData *kd = nil;
    struct { struct lightmap_page *p; __typeof__(key) k; } lk;
    if (!dynamic) {
        for (int i = 0; i < 8; i++) key.sample[i] = IDX((uint32_t)i * (ni - 1) / 7);
        memset(&lk, 0, sizeof lk), lk.p = p, lk.k = key;
        void *seen;
        if (la_get(&lightmap_read_la, &lk, sizeof lk, &seen)) return p;
        kd = [NSData dataWithBytes:&key length:sizeof key];
        if ([p->ranges containsObject:kd]) {
            la_put(&lightmap_read_la, &lk, sizeof lk, p);
            return p;
        }
    }

    // Source draws the map's own unmoving vertices through a dynamic index buffer, the same
    // indices frame after frame: those are known by the indices, with nothing read or copied.
    int by_index = dynamic && !(v->usage & 0x200) && v->rewrites < 8;
    if (by_index) {
        memset(&lk, 0, sizeof lk), lk.p = p, lk.k = key;
        lk.k.ib = bytes_hash(ip, (size_t)ni * isz), lk.k.start = is32;
        void *seen;
        if (la_get(&lightmap_read_la, &lk, sizeof lk, &seen)) return p;
    }

    // Corners joined within a triangle and where their lightmap coordinates are the same.
    uint64_t(*corner)[2] = malloc(sizeof *corner * ni);
    uint32_t *up = malloc(sizeof *up * ni);
    float(*uv)[2] = malloc(sizeof *uv * ni), (*dv)[2] = malloc(sizeof *dv * ni);
    float(*pos)[3] = rec ? malloc(sizeof *pos * ni) : NULL;
    const uint8_t *vd = (const uint8_t *)bl_g2h(v->mem) + key.off;
    uint32_t n = 0;
    for (uint32_t i = 0; i < ni; i++) {
        int64_t vi = (int64_t)base_vertex + IDX(i);
        if (vi < 0 || (uint64_t)vi * stride + key.off - el[uv_el].offset + stride > v->size) break;
        memcpy(uv[i], vd + (size_t)vi * stride, 8);
        if (step) memcpy(dv[i], vd + (size_t)vi * stride + step, 8);
        if (rec) memcpy(pos[i], vd + (size_t)vi * stride + pos_off, 12);
        corner[i][0] = lightmap_uv_key(uv[i]), corner[i][1] = i;
        up[i] = i - i % 3;
        n = i + 1;
    }
#undef IDX
    n -= n % 3;
    if (dynamic) {
        struct { uint64_t hash; uint32_t n; int32_t bumped; } ck = {0xcbf29ce484222325ull, n, bumped};
        for (uint32_t i = 0; i < n; i++) {
            ck.hash = (ck.hash ^ corner[i][0]) * 0x100000001b3ull, ck.hash ^= ck.hash >> 29;
            if (step) ck.hash = (ck.hash ^ lightmap_uv_key(dv[i])) * 0x100000001b3ull, ck.hash ^= ck.hash >> 29;
        }
        kd = [NSData dataWithBytes:&ck length:sizeof ck];
        if ([p->ranges containsObject:kd]) {
            free(uv), free(dv), free(pos), free(up), free(corner);
            if (by_index) la_put(&lightmap_read_la, &lk, sizeof lk, p);
            return p;
        }
    }
    if (p->ranges.count >= LIGHTMAP_MAX_RANGES) [p->ranges removeAllObjects], la_clear(&lightmap_read_la);
    [p->ranges addObject:kd];
    if (!dynamic || by_index) la_put(&lightmap_read_la, &lk, sizeof lk, p);
    lightmap_reads++;
    qsort(corner, n, sizeof *corner, lightmap_corner_cmp);
    for (uint32_t i = 1; i < n; i++)
        if (corner[i][0] == corner[i - 1][0]) {
            uint32_t a = lightmap_root(up, (uint32_t)corner[i][1]), c = lightmap_root(up, (uint32_t)corner[i - 1][1]);
            if (a != c) up[a] = c;
        }
    // For the rebake, three corners of each surface: the first, the one furthest from it,
    // and the one furthest from the line through those (fa[root], fb[root]).
    uint32_t *fa = NULL, *fb = NULL;
    if (rec) {
        fa = malloc(sizeof *fa * (n ? n : 1)), fb = malloc(sizeof *fb * (n ? n : 1));
        float *d = malloc(sizeof *d * (n ? n : 1));
        for (uint32_t i = 0; i < n; i++) fa[i] = fb[i] = i, d[i] = -1.0f;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t r = lightmap_root(up, i);
            float e[3] = {pos[i][0] - pos[r][0], pos[i][1] - pos[r][1], pos[i][2] - pos[r][2]};
            float dd = e[0] * e[0] + e[1] * e[1] + e[2] * e[2];
            if (dd > d[r]) d[r] = dd, fa[r] = i;
        }
        for (uint32_t i = 0; i < n; i++) d[i] = -1.0f;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t r = lightmap_root(up, i);
            const float *a = pos[r], *c = pos[fa[r]];
            float e[3] = {c[0] - a[0], c[1] - a[1], c[2] - a[2]}, q[3] = {pos[i][0] - a[0], pos[i][1] - a[1], pos[i][2] - a[2]};
            float x[3] = {e[1] * q[2] - e[2] * q[1], e[2] * q[0] - e[0] * q[2], e[0] * q[1] - e[1] * q[0]};
            float dd = x[0] * x[0] + x[1] * x[1] + x[2] * x[2];
            if (dd > d[r]) d[r] = dd, fb[r] = i;
        }
        free(d);
    }
    // Each surface's bounds, in texels: its coordinates are at texel centres.
    float(*box)[4] = malloc(sizeof *box * (n ? n : 1));
    for (uint32_t i = 0; i < n; i++) box[i][0] = box[i][1] = INFINITY, box[i][2] = box[i][3] = -INFINITY;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t r = lightmap_root(up, i);
        float x = uv[i][0] * (float)p->w, y = uv[i][1] * (float)p->h;
        box[r][0] = fminf(box[r][0], x), box[r][1] = fminf(box[r][1], y);
        box[r][2] = fmaxf(box[r][2], x), box[r][3] = fmaxf(box[r][3], y);
    }
    for (uint32_t i = 0; i < n; i++) {
        if (lightmap_root(up, i) != i) continue;
        float *bx = box[i];
        if (!(bx[0] >= -0.01f * p->w && bx[2] <= 1.01f * p->w && bx[1] >= -0.01f * p->h && bx[3] <= 1.01f * p->h))
            continue;  // not a page's coordinates
        int x0 = (int)floorf(bx[0] + 1e-3f), y0 = (int)floorf(bx[1] + 1e-3f);
        int x1 = (int)ceilf(bx[2] - 1e-3f), y1 = (int)ceilf(bx[3] - 1e-3f);
        x0 = x0 < 0 ? 0 : x0, y0 = y0 < 0 ? 0 : y0;
        x1 = x1 > (int)p->w ? (int)p->w : x1, y1 = y1 > (int)p->h ? (int)p->h : y1;
        if (x1 <= x0 || y1 <= y0) continue;
        int fresh = 0;
        // Bump-mapped: the flat copy and the three for the bump directions, a step apart.
        int sx = step ? (int)lroundf(dv[i][0] * (float)p->w) : 0, sy = step ? (int)lroundf(dv[i][1] * (float)p->h) : 0;
        for (int c = 0; c < (step ? 4 : 1); c++) {
            int cx0 = x0 + c * sx, cy0 = y0 + c * sy, cx1 = x1 + c * sx, cy1 = y1 + c * sy;
            if (cx0 < 0 || cy0 < 0 || cx1 > (int)p->w || cy1 > (int)p->h) break;
            uint16_t r[4] = {(uint16_t)cx0, (uint16_t)cy0, (uint16_t)cx1, (uint16_t)cy1};
            for (int y = cy0; y < cy1; y++)
                for (int x = cx0; x < cx1; x++) {
                    uint16_t *t = p->rects + ((size_t)y * p->w + x) * 4;
                    if (!t[2]) memcpy(t, r, sizeof r), fresh = 1;
                    else if (memcmp(t, r, sizeof r) && t[2] != t[0]) {
                        // Two surfaces claim the texel: neither rectangle is sure there, and
                        // it is read bilinear (x1 = x0).
                        t[0] = t[1] = t[2] = t[3] = 1;
                        lightmap_clashes++;
                    }
                }
            lightmap_dirty(p->dirty, cx0, cy0, cx1, cy1);
            lightmap_dirty(p->rb_dirty, cx0, cy0, cx1, cy1);
        }
        lightmap_surfaces += fresh;
        if (rec && fresh) {
            uint16_t r[4] = {(uint16_t)x0, (uint16_t)y0, (uint16_t)x1, (uint16_t)y1};
            uint32_t three[3] = {i, fa[i], fb[i]};
            lightmap_rebake_note(p, r, sx, sy, step ? 4 : 1, (const float(*)[3])pos, (const float(*)[2])uv, three);
        }
    }
    free(box), free(uv), free(dv), free(pos), free(fa), free(fb), free(up), free(corner);
    return p;
}

// Props smoothed (prop_smooth.c, BL_PROP_TESS): the world view's rigid models (no bones in
// their vertex shader, no lightmap coordinates: props, not the map's own surfaces), drawn
// split into BL_TESS segments per edge and rounded, by the game's own shaders. Made once
// per mesh on the CPU, from its vertex buffers (static ones only) and index range; NULL
// for anything else, or where nothing would move (boxes, flat panels).
struct prop_swap {
    id<MTLBuffer> vb[16], ib;  // per stream, in its own layout; triangles
    uint32_t nidx;
};
static struct prop_swap *prop_swap;  // the draw's, while d3d_render_draw draws it
static NSMutableDictionary<NSData *, NSValue *> *prop_swaps;
static struct lookaside prop_la;  // in front of prop_swaps
static size_t prop_bytes;  // all of them, held to PROP_MAX_BYTES
#define PROP_MAX_BYTES ((size_t)768 << 20)

// Smoothed and remodelled props' key: the buffers' serials (dropped with the buffers,
// swaps_forget), layout and range, and a sample of the indices.
struct prop_key {
    uint64_t vb[16];
    uint32_t off[16], stride[16], rewrites[16];
    uint64_t ib;
    uint32_t start, count, sample[16];
    int32_t base;
    int split;
};

static struct prop_swap *prop_swap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                       uint32_t count, int32_t base_vertex)
{
    if (!env_prop_tess || env_tess < 2 || view_state != 1 || !s->vs || !s->indices || !s->render_target[0] ||
        s->render_target[0] != s->back_buffer || count < 8 || count > 20000 || nel > 32)
        return NULL;
    BLShader *vs = shader_of(s->vs);
    for (int i = 0; i < 16; i++)
        if ((vs->info.input_mask & (1u << i)) && (vs->info.input_usage[i] == 1 || vs->info.input_usage[i] == 2))
            return NULL;
    struct prop_elem pel[32];
    int has_pos = 0, has_nrm = 0;
    struct prop_key key;
    memset(&key, 0, sizeof key);
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16 || el[i].usage == 9 || (el[i].usage == 5 && el[i].index > 0)) return NULL;  // lightmapped: the map
        if (el[i].usage == 0 && el[i].index == 0 && el[i].type == 2) has_pos = 1;
        if (el[i].usage == 3 && el[i].index == 0 && el[i].type == 2) has_nrm = 1;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        if (!v || !v->mem || (v->usage & 0x200) || v->rewrites >= 8 || v->dirty || !s->stream_stride[b]) return NULL;
        key.vb[b] = v->serial, key.off[b] = s->stream_offset[b], key.stride[b] = s->stream_stride[b];
        key.rewrites[b] = (uint32_t)v->rewrites;
    }
    if (!has_pos || !has_nrm) return NULL;
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if (!ibo->mem || (uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
#define IDX(i) (is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i])
    // Index buffers are read per draw, with no note of rewrites: a sample of this range
    // in the key stands for its contents.
    for (int i = 0; i < 16; i++) key.sample[i] = IDX((uint32_t)i * (ni - 1) / 15);
    key.ib = ibo->serial, key.start = start, key.count = count, key.base = base_vertex, key.split = env_tess;
    void *seen;
    if (la_get(&prop_la, &key, sizeof key, &seen)) return ((struct prop_swap *)seen)->nidx ? seen : NULL;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!prop_swaps) prop_swaps = [NSMutableDictionary new];
    NSValue *hit = prop_swaps[kd];
    if (hit) {
        struct prop_swap *p = hit.pointerValue;
        la_put(&prop_la, &key, sizeof key, p);
        return p->nidx ? p : NULL;
    }
    struct prop_swap *p = calloc(1, sizeof *p);
    prop_swaps[kd] = [NSValue valueWithPointer:p];
    la_put(&prop_la, &key, sizeof key, p);
    uint32_t *idx = malloc(sizeof *idx * ni);
    if (!idx) return NULL;
    for (uint32_t i = 0; i < ni; i++) idx[i] = (uint32_t)(base_vertex + (int32_t)IDX(i));
#undef IDX
    struct prop_in in = {.el = pel, .nel = nel, .idx = idx, .ntris = count, .split = env_tess};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        struct obj *v = s->stream[b];
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    struct prop_out o;
    int r = prop_smooth(&in, &o);
    free(idx);
    static int logged;
    size_t bytes = (size_t)o.nidx * 4;
    for (int b = 0; b < 16; b++)
        if (o.data[b]) bytes += (size_t)o.nverts * in.stride[b];
    // Moved less than a thousandth of a triangle: flat, nothing to gain.
    if (r == 0 && o.moved > 1e-3f && prop_bytes + bytes <= PROP_MAX_BYTES) {
        for (int b = 0; b < 16; b++)
            if (o.data[b])
                p->vb[b] = [mtl newBufferWithBytes:o.data[b] length:(NSUInteger)o.nverts * in.stride[b]
                                           options:MTLResourceStorageModeShared];
        p->ib = [mtl newBufferWithBytes:o.idx length:(NSUInteger)o.nidx * 4 options:MTLResourceStorageModeShared];
        p->nidx = o.nidx;
        prop_bytes += bytes;
        if (logged++ < 40)
            fprintf(stderr, "[metal] prop smoothed: %u triangles into %u, %u corners on sharp edges, moved up to %.1f%% (%zu MB in all)\n",
                    count, o.nidx / 3, o.sharp, 100 * o.moved, prop_bytes >> 20);
    } else if (r == 0 && prop_bytes + bytes > PROP_MAX_BYTES)
        LOG_ONCE("[metal] props: %zu MB smoothed, no more\n", prop_bytes >> 20);
    prop_smooth_free(&o);
    return p->nidx ? p : NULL;
}

// Props remodelled (prop_remodel.c): a mesh whose triangles are exactly one a remodel
// was made for, drawn as the remodel in any pass. Looked up once per vertex and index
// range, of static buffers only (the game rewrites dynamic ones every frame), and only
// for draws of a listed mesh's size; NULL for anything else.
static NSMutableDictionary<NSData *, NSValue *> *remodel_swaps;
static struct lookaside remodel_la;  // in front of remodel_swaps

static struct prop_swap *remodel_swap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                          uint32_t count, int32_t base_vertex)
{
    if (env_remodel_off || !s->indices || (s->indices->usage & 0x200) || nel > 32 || !prop_remodel_listed(count))
        return NULL;
    struct prop_elem pel[32];
    struct prop_key key;
    memset(&key, 0, sizeof key);
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return NULL;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        if (!v || !v->mem || (v->usage & 0x200) || v->rewrites >= 8 || v->dirty || !s->stream_stride[b]) return NULL;
        key.vb[b] = v->serial, key.off[b] = s->stream_offset[b], key.stride[b] = s->stream_stride[b];
        key.rewrites[b] = (uint32_t)v->rewrites;
    }
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if (!ibo->mem || (uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
#define IDX(i) (is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i])
    for (int i = 0; i < 16; i++) key.sample[i] = IDX((uint32_t)i * (ni - 1) / 15);  // as prop_swap_for
    key.ib = ibo->serial, key.start = start, key.count = count, key.base = base_vertex;
    void *seen;
    if (la_get(&remodel_la, &key, sizeof key, &seen)) return ((struct prop_swap *)seen)->nidx ? seen : NULL;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!remodel_swaps) remodel_swaps = [NSMutableDictionary new];
    NSValue *hit = remodel_swaps[kd];
    if (hit) {
        struct prop_swap *p = hit.pointerValue;
        la_put(&remodel_la, &key, sizeof key, p);
        return p->nidx ? p : NULL;
    }
    struct prop_swap *p = calloc(1, sizeof *p);
    remodel_swaps[kd] = [NSValue valueWithPointer:p];
    la_put(&remodel_la, &key, sizeof key, p);
    uint32_t *idx = malloc(sizeof *idx * ni);
    if (!idx) return NULL;
    for (uint32_t i = 0; i < ni; i++) idx[i] = (uint32_t)(base_vertex + (int32_t)IDX(i));
#undef IDX
    struct prop_in in = {.el = pel, .nel = nel, .idx = idx, .ntris = count};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        struct obj *v = s->stream[b];
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    struct prop_out o;
    char name[256];
    if (prop_remodel(&in, &o, name, sizeof name)) {
        for (int b = 0; b < 16; b++)
            if (o.data[b])
                p->vb[b] = [mtl newBufferWithBytes:o.data[b] length:(NSUInteger)o.nverts * in.stride[b]
                                           options:MTLResourceStorageModeShared];
        p->ib = [mtl newBufferWithBytes:o.idx length:(NSUInteger)o.nidx * 4 options:MTLResourceStorageModeShared];
        p->nidx = o.nidx;
        static NSMutableSet *logged;
        if (!logged) logged = [NSMutableSet set];
        if (![logged containsObject:@(name)]) {
            [logged addObject:@(name)];
            fprintf(stderr, "[remodel] %s: %u triangles drawn as %u\n", name, count, o.nidx / 3);
        }
    }
    free(idx);
    prop_smooth_free(&o);
    return p->nidx ? p : NULL;
}

// Brush entities remodelled (prop_remodel.c, tools/brush_panels.py): a door's faces drawn
// as a remodel with real panels. The game builds a brush model's indices anew every frame
// (somewhere new in a dynamic buffer), so the draw is known by the points it uses, in the
// model's own space: the door moves as the game moves it. Made once per key and vertex
// layout; looked up only for draws of a listed brush remodel's size, and kept only for
// keys listed (draws of 2 or 4 triangles are most sprites, decals and particles, whose
// points change all the time).
static NSMutableDictionary<NSData *, NSValue *> *brush_swaps;
static struct lookaside brush_la;  // in front of brush_swaps

static struct prop_swap *brush_swap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                        uint32_t count, int32_t base_vertex)
{
    if (env_remodel_off || !s->indices || nel > 32 || !prop_remodel_brush_listed(count)) return NULL;
    struct prop_elem pel[32];
    struct {
        uint64_t pos;
        uint32_t count, nel, stride[16];
        struct prop_elem el[32];
    } key;
    memset(&key, 0, sizeof key);
    struct prop_in in = {.el = pel, .nel = nel, .ntris = count};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return NULL;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        if (!v || !v->mem || !st) return NULL;
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if (!ibo->mem || (uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
    uint32_t idx[ni];
    for (uint32_t i = 0; i < ni; i++)
        idx[i] = (uint32_t)(base_vertex + (int32_t)(is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i]));
    in.idx = idx;
    if (!(key.pos = prop_remodel_brush_key(&in)) || !prop_remodel_brush_known(key.pos, count)) return NULL;
    key.count = count, key.nel = (uint32_t)nel;
    memcpy(key.stride, in.stride, sizeof key.stride);
    memcpy(key.el, pel, sizeof *pel * (size_t)nel);
    void *seen;
    if (la_get(&brush_la, &key, sizeof key, &seen)) return ((struct prop_swap *)seen)->nidx ? seen : NULL;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!brush_swaps) brush_swaps = [NSMutableDictionary new];
    NSValue *hit = brush_swaps[kd];
    if (hit) {
        struct prop_swap *p = hit.pointerValue;
        la_put(&brush_la, &key, sizeof key, p);
        return p->nidx ? p : NULL;
    }
    struct prop_swap *p = calloc(1, sizeof *p);
    brush_swaps[kd] = [NSValue valueWithPointer:p];
    la_put(&brush_la, &key, sizeof key, p);
    struct prop_out o;
    char name[256];
    if (prop_remodel_brush(&in, &o, name, sizeof name)) {
        for (int b = 0; b < 16; b++)
            if (o.data[b])
                p->vb[b] = [mtl newBufferWithBytes:o.data[b] length:(NSUInteger)o.nverts * in.stride[b]
                                           options:MTLResourceStorageModeShared];
        p->ib = [mtl newBufferWithBytes:o.idx length:(NSUInteger)o.nidx * 4 options:MTLResourceStorageModeShared];
        p->nidx = o.nidx;
        int tangents = 0;
        for (int i = 0; i < nel; i++) tangents += (pel[i].usage == 6 || pel[i].usage == 7) && pel[i].type == 2;
        fprintf(stderr, "[remodel] %s: %u triangles drawn as %u (%s index buffer, %d tangent elements turned)\n", name,
                count, o.nidx / 3, (ibo->usage & 0x200) ? "dynamic" : "static", tangents);
    }
    prop_smooth_free(&o);
    return p->nidx ? p : NULL;
}

// A map's faces remodelled one by one (prop_remodel_faces, tools/brush_arches.py: the
// Asylum's arches): any draw with a texture some remodelled faces use is looked at, its
// faces found by the vertices they share and keyed by their points, and the remodelled ones
// swapped, the rest kept. The world's indices are written anew as it is seen, so a draw is
// known by its buffers, range and a hash of its indices; one per set of faces drawn, all let
// go past FACE_SWAPS_MAX.
static void prop_swap_release(struct prop_swap *p, size_t *bytes);
static NSMutableDictionary<NSData *, NSValue *> *face_swaps;
static struct lookaside face_la;  // in front of face_swaps
#define FACE_SWAPS_MAX 512

static struct prop_swap *face_swap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                       uint32_t count, int32_t base_vertex)
{
    if (env_remodel_off || !s->indices || nel > 32 || !count) return NULL;
    int any = 0;
    for (int i = 0; i < 8 && !any; i++) any = s->texture[i] && s->texture[i]->type == OBJ_TEXTURE && s->texture[i]->faces;
    if (!any) return NULL;
    struct prop_elem pel[32];
    struct {
        uint64_t vb[16], ib, ihash;
        uint32_t off[16], stride[16], rewrites[16], start, count, nel;
        int32_t base;
        struct prop_elem el[32];
    } key;
    memset(&key, 0, sizeof key);
    struct prop_in in = {.el = pel, .nel = nel, .ntris = count};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return NULL;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        if (!v || !v->mem || !st) return NULL;
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
        key.vb[b] = v->serial, key.off[b] = off, key.stride[b] = st, key.rewrites[b] = (uint32_t)v->rewrites;
    }
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if (!ibo->mem || (uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
    key.ib = ibo->serial, key.ihash = bytes_hash(ip, (size_t)ni * isz);
    key.start = start, key.count = count, key.nel = (uint32_t)nel, key.base = base_vertex;
    memcpy(key.el, pel, sizeof *pel * (size_t)nel);
    void *seen;
    if (la_get(&face_la, &key, sizeof key, &seen)) return ((struct prop_swap *)seen)->nidx ? seen : NULL;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!face_swaps) face_swaps = [NSMutableDictionary new];
    NSValue *hit = face_swaps[kd];
    if (hit) {
        struct prop_swap *p = hit.pointerValue;
        la_put(&face_la, &key, sizeof key, p);
        return p->nidx ? p : NULL;
    }
    if (face_swaps.count >= FACE_SWAPS_MAX) {
        for (NSData *k in face_swaps) prop_swap_release(face_swaps[k].pointerValue, NULL);
        [face_swaps removeAllObjects];
        la_clear(&face_la);
    }
    uint32_t *idx = malloc(sizeof *idx * ni);
    if (!idx) return NULL;
    for (uint32_t i = 0; i < ni; i++)
        idx[i] = (uint32_t)(base_vertex + (int32_t)(is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i]));
    in.idx = idx;
    struct prop_swap *p = calloc(1, sizeof *p);
    face_swaps[kd] = [NSValue valueWithPointer:p];
    la_put(&face_la, &key, sizeof key, p);
    struct prop_out o;
    char name[256];
    uint32_t swapped;
    if (prop_remodel_faces(&in, &o, name, sizeof name, &swapped)) {
        for (int b = 0; b < 16; b++)
            if (o.data[b])
                p->vb[b] = [mtl newBufferWithBytes:o.data[b] length:(NSUInteger)o.nverts * in.stride[b]
                                           options:MTLResourceStorageModeShared];
        p->ib = [mtl newBufferWithBytes:o.idx length:(NSUInteger)o.nidx * 4 options:MTLResourceStorageModeShared];
        p->nidx = o.nidx;
        static NSMutableSet *logged;
        if (!logged) logged = [NSMutableSet set];
        if (![logged containsObject:@(name)]) {
            [logged addObject:@(name)];
            fprintf(stderr, "[remodel] %s and %u more faces swapped in a %u-triangle draw, drawn as %u\n", name,
                    swapped - 1, count, o.nidx / 3);
        }
    }
    free(idx);
    prop_smooth_free(&o);
    return p->nidx ? p : NULL;
}

// The texture drawn, by the game's name (lookalike models share parts and differ in it), or NULL.
static const char *ue_texture_name(struct d3d_state *s)
{
    struct obj *t0 = s->texture[0];
    if (!t0 || t0->type != OBJ_TEXTURE || !t0->subs[0] || !t0->subs[0]->mem) return NULL;
    return t0->tex_name ? t0->tex_name
                        : bl_tex_name(t0->width, t0->height, t0->format, bl_g2h(t0->subs[0]->mem), t0->subs[0]->pitch);
}

// A draw's vertices and triangles as ue_scene.c reads them (pel and in filled), from its
// buffers as they are now; the vertex numbers (malloc'd, base vertex added), or NULL.
static uint32_t *ue_draw_in(struct d3d_state *s, struct element *el, int nel, uint32_t start, uint32_t count,
                            int32_t base_vertex, struct prop_elem *pel, struct prop_in *in)
{
    struct obj *ibo = s->indices;
    if (!ibo || !ibo->mem || nel > 32) return NULL;
    memset(in, 0, sizeof *in);
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return NULL;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        if (!v || !v->mem || !s->stream_stride[b]) return NULL;
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        in->data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in->stride[b] = st, in->nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if ((uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
    uint32_t *idx = malloc(sizeof *idx * (ni ? ni : 1));
    if (!idx) return NULL;
    for (uint32_t i = 0; i < ni; i++)
        idx[i] = (uint32_t)(base_vertex + (int32_t)(is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i]));
    in->el = pel, in->nel = nel, in->idx = idx, in->ntris = count;
    return idx;
}

// A strip of a material drawn as a face (ue_scene_streamed): its vertices for Unreal too.
static void ue_face_capture(struct d3d_state *s, struct element *el, int nel, uint32_t start, uint32_t count,
                            int32_t base_vertex, int strip, int run)
{
    struct prop_elem pel[32];
    struct prop_in in;
    uint32_t *idx = ue_draw_in(s, el, nel, start, count, base_vertex, pel, &in);
    if (!idx) return;
    ue_scene_face(strip, run, &in, (const uint32_t (*)[4])s->vs_f);
    free(idx);
}

// Whether a draw from dynamic buffers is a model's face (ue_scene.h), which is Unreal's to draw
// then: noted when drawn into the picture.
static int ue_face_for(struct d3d_state *s, struct element *el, int nel, uint32_t start, uint32_t count,
                       int32_t base_vertex)
{
    if (!s->indices || nel > 32 || count < 8 || !ue_scene_listed(count)) return 0;
    int dynamic = (s->indices->usage & 0x200) != 0;
    for (int i = 0; i < nel && !dynamic; i++) {
        struct obj *v = el[i].stream < 16 ? s->stream[el[i].stream] : NULL;
        dynamic = v && ((v->usage & 0x200) || v->rewrites >= 8);
    }
    struct obj *t0 = s->texture[0];  // a face's texture is one the game names when it is uploaded
    const char *tex = dynamic && t0 && t0->type == OBJ_TEXTURE ? t0->tex_name : NULL;
    if (!tex) return 0;
    struct prop_elem pel[32];
    struct prop_in in;
    uint32_t *idx = ue_draw_in(s, el, nel, start, count, base_vertex, pel, &in);
    if (!idx) return 0;
    int strip = ue_scene_dynamic_strip(&in, tex);
    if (strip >= 0 && s->render_target[0] == s->back_buffer) ue_scene_face(strip, -1, &in, (const uint32_t (*)[4])s->vs_f);
    free(idx);
    return strip >= 0;
}

// BL_UE_PLAY=1: which strip of which model a draw is (ue_scene.c), for Unreal to draw the
// model instead. Looked up once per vertex and index range, of static buffers only, and
// only for draws of a listed strip's size; -1 for anything else.
static NSMutableDictionary<NSData *, NSNumber *> *ue_strips;
static struct lookaside ue_strip_la;  // in front of ue_strips

static int ue_strip_for(struct d3d_state *s, struct element *el, int nel, uint32_t start, uint32_t count,
                        int32_t base_vertex)
{
    if (!s->indices || (s->indices->usage & 0x200) || nel > 32 || !ue_scene_listed(count)) return -1;
    struct prop_elem pel[32];
    struct prop_key key;
    memset(&key, 0, sizeof key);
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return -1;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        if (!v || !v->mem || (v->usage & 0x200) || v->rewrites >= 8 || v->dirty || !s->stream_stride[b]) return -1;
        key.vb[b] = v->serial, key.off[b] = s->stream_offset[b], key.stride[b] = s->stream_stride[b];
        key.rewrites[b] = (uint32_t)v->rewrites;
    }
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if (!ibo->mem || (uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return -1;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
#define IDX(i) (is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i])
    for (int i = 0; i < 16; i++) key.sample[i] = IDX((uint32_t)i * (ni - 1) / 15);  // as prop_swap_for
    key.ib = ibo->serial, key.start = start, key.count = count, key.base = base_vertex;
    void *seen;
    if (la_get(&ue_strip_la, &key, sizeof key, &seen)) return (int)(intptr_t)seen - 1;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!ue_strips) ue_strips = [NSMutableDictionary new];
    NSNumber *hit = ue_strips[kd];
    if (hit) {
        la_put(&ue_strip_la, &key, sizeof key, (void *)(intptr_t)(hit.intValue + 1));
        return hit.intValue;
    }
    uint32_t *idx = malloc(sizeof *idx * ni);
    if (!idx) return -1;
    for (uint32_t i = 0; i < ni; i++) idx[i] = (uint32_t)(base_vertex + (int32_t)IDX(i));
#undef IDX
    struct prop_in in = {.el = pel, .nel = nel, .idx = idx, .ntris = count};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        struct obj *v = s->stream[b];
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    int strip = ue_scene_strip(&in, ue_texture_name(s));
    free(idx);
    ue_strips[kd] = @(strip);
    la_put(&ue_strip_la, &key, sizeof key, (void *)(intptr_t)(strip + 1));
    return strip;
}

// And which brush entity (a door, a lift) a lightmapped draw is (ue_scene.c), or -1: read
// from its first triangle each time, as the game builds a brush model's draws anew each frame.
static int ue_brush_for(struct d3d_state *s, struct element *el, int nel, uint32_t start, int32_t base_vertex)
{
    int lightmapped = 0;
    for (int i = 0; i < nel; i++) lightmapped |= el[i].usage == 5 && el[i].index > 0;
    if (!lightmapped || !s->indices || !s->indices->mem || nel > 32) return -1;
    struct prop_elem pel[32];
    struct prop_in in = {.el = pel, .nel = nel, .ntris = 1};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return -1;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        if (!v || !v->mem || !s->stream_stride[b]) return -1;
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, idx[3];
    if ((uint64_t)start * isz + 3 * isz > ibo->size) return -1;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
    for (int i = 0; i < 3; i++)
        idx[i] = (uint32_t)(base_vertex + (int32_t)(is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i]));
    in.idx = idx;
    return ue_scene_brush(&in, (const uint32_t (*)[4])s->vs_f);
}

// Characters remodelled (char_remodel.c): a skinned draw whose texture has a rebuild made
// for it (tex_detail.m bl_detail_body), drawn as the rebuild in any pass. Made once per
// draw (its static buffers, range and texture); NULL for anything else, and a swap with
// nidx 0 for a draw of the model none of whose triangles are drawn.
struct char_key {
    struct prop_key p;
    uint64_t tex;
};
static NSMutableDictionary<NSData *, NSValue *> *char_swaps;
static struct lookaside char_la;  // in front of char_swaps

static struct prop_swap *char_swap_for(struct d3d_state *s, struct element *el, int nel, uint32_t start,
                                       uint32_t count, int32_t base_vertex)
{
    struct obj *t0 = s->texture[0];
    if (!s->vs || !s->indices || (s->indices->usage & 0x200) || nel > 32 || !t0 || t0->type != OBJ_TEXTURE ||
        !t0->subs[0] || !t0->subs[0]->mem)
        return NULL;
    int skinned = 0;
    for (int i = 0; i < nel; i++) skinned |= el[i].usage == 1 || el[i].usage == 2;
    if (!skinned) return NULL;
    struct prop_elem pel[32];
    struct char_key key;
    memset(&key, 0, sizeof key);
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16) return NULL;
        pel[i] = (struct prop_elem){el[i].stream, el[i].offset, el[i].type, el[i].usage, el[i].index};
        struct obj *v = s->stream[b];
        if (!v || !v->mem || (v->usage & 0x200) || v->rewrites >= 8 || v->dirty || !s->stream_stride[b]) return NULL;
        key.p.vb[b] = v->serial, key.p.off[b] = s->stream_offset[b], key.p.stride[b] = s->stream_stride[b];
        key.p.rewrites[b] = (uint32_t)v->rewrites;
    }
    struct obj *ibo = s->indices;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ni = count * 3;
    if (!ibo->mem || (uint64_t)start * isz + (uint64_t)ni * isz > ibo->size) return NULL;
    const uint8_t *ip = (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
#define IDX(i) (is32 ? ((const uint32_t *)ip)[i] : ((const uint16_t *)ip)[i])
    for (int i = 0; i < 16; i++) key.p.sample[i] = IDX((uint32_t)i * (ni - 1) / 15);  // as prop_swap_for
    key.p.ib = ibo->serial, key.p.start = start, key.p.count = count, key.p.base = base_vertex;
    key.tex = t0->serial;
    void *seen;
    if (la_get(&char_la, &key, sizeof key, &seen)) return seen;
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (!char_swaps) char_swaps = [NSMutableDictionary new];
    NSValue *hit = char_swaps[kd];
    if (hit) {
        la_put(&char_la, &key, sizeof key, hit.pointerValue);
        return hit.pointerValue;
    }
    char_swaps[kd] = [NSValue valueWithPointer:NULL];
    la_put(&char_la, &key, sizeof key, NULL);
    id<MTLTexture> color;
    detail_normal_timed(mtl, t0->serial, 0, t0->fills, t0->width, t0->height, t0->format, bl_g2h(t0->subs[0]->mem), t0->subs[0]->pitch,
                        &color);
    const char *name = NULL;
    const struct bl_body_mesh *bm = bl_detail_body(t0->serial, t0->width, t0->height, &name);
    if (!bm) return NULL;
    uint32_t *idx = malloc(sizeof *idx * ni);
    if (!idx) return NULL;
    for (uint32_t i = 0; i < ni; i++) idx[i] = (uint32_t)(base_vertex + (int32_t)IDX(i));
#undef IDX
    struct prop_in in = {.el = pel, .nel = nel, .idx = idx, .ntris = count};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        struct obj *v = s->stream[b];
        uint32_t off = s->stream_offset[b], st = s->stream_stride[b];
        in.data[b] = (const uint8_t *)bl_g2h(v->mem) + off;
        in.stride[b] = st, in.nverts[b] = v->size > off ? (v->size - off) / st : 0;
    }
    struct prop_out o;
    struct prop_swap *p = NULL;
    if (char_remodel(&in, bm, name, &o)) {
        p = calloc(1, sizeof *p);
        if (o.nidx) {
            for (int b = 0; b < 16; b++)
                if (o.data[b])
                    p->vb[b] = [mtl newBufferWithBytes:o.data[b] length:(NSUInteger)o.nverts * in.stride[b]
                                               options:MTLResourceStorageModeShared];
            p->ib = [mtl newBufferWithBytes:o.idx length:(NSUInteger)o.nidx * 4 options:MTLResourceStorageModeShared];
        }
        p->nidx = o.nidx;
        char_swaps[kd] = [NSValue valueWithPointer:p];
        la_put(&char_la, &key, sizeof key, p);
    }
    free(idx);
    prop_smooth_free(&o);
    return p;
}

// Hair, smoothed and remodelled props of buffers the game freed (d3d_render_forget), let go
// between frames.
static void prop_swap_release(struct prop_swap *p, size_t *bytes)
{
    if (!p) return;
    size_t n = p->ib.length;
    for (int b = 0; b < 16; b++) n += p->vb[b].length, p->vb[b] = nil;
    p->ib = nil;
    if (bytes) *bytes -= n < *bytes ? n : *bytes;
    free(p);
}

static void swaps_forget(void)
{
    if (!dead_buffers.count) return;
    NSMutableArray<NSData *> *gone = [NSMutableArray new];
    for (NSData *kd in hair_swaps) {
        const struct hair_key *k = kd.bytes;
        if ([dead_buffers containsObject:@(k->vb)] || [dead_buffers containsObject:@(k->ib)]) [gone addObject:kd];
    }
    for (NSData *kd in gone) {
        struct hair_swap *hs = hair_swaps[kd].pointerValue;
        if (hs) {
            for (int i = 0; i < hair_ncaps; i++)
                if (hair_caps[i].hs == hs) hair_caps[i].hs = NULL;
            hsim_free(hs->sim), free(hs->rest), free(hs->scalp);
            hs->vb = hs->ib = hs->base_ib = hs->strand = hs->cap = hs->col = hs->base_vb = hs->own_ib = nil, hs->own_vb = hs->sway_buf = hs->sway_st = nil, hs->tex = hs->base_tex = nil, free(hs);
        }
        [hair_swaps removeObjectForKey:kd];
    }
    if (gone.count) la_clear(&hair_la);
    NSMutableDictionary<NSData *, NSValue *> *props[3] = {prop_swaps, remodel_swaps, char_swaps};
    struct lookaside *las[3] = {&prop_la, &remodel_la, &char_la};
    for (int d = 0; d < 3; d++) {
        [gone removeAllObjects];
        for (NSData *kd in props[d]) {
            const struct prop_key *k = kd.bytes;
            int dead = [dead_buffers containsObject:@(k->ib)];
            for (int b = 0; b < 16 && !dead; b++) dead = k->vb[b] && [dead_buffers containsObject:@(k->vb[b])];
            if (dead) [gone addObject:kd];
        }
        for (NSData *kd in gone) {
            prop_swap_release(props[d][kd].pointerValue, d == 0 ? &prop_bytes : NULL);
            [props[d] removeObjectForKey:kd];
        }
        if (gone.count) la_clear(las[d]);
    }
    [dead_buffers removeAllObjects];
}

static void render_draw(struct d3d_state *s, uint32_t type, int32_t base_vertex, uint32_t min_index, uint32_t nverts,
                        uint32_t start, uint32_t count, int indexed);

// --- the rain after the upscaler ---------------------------------------------------------
// The rain's drops and splashes (the rain sheet's, rain_kind) are thin, fast and
// see-through, and write no depth or motion of their own, so the temporal scalers blend them
// with earlier frames: MetalFX and FSR 4 smeared them or lost them. (MetalFX takes a reactive
// mask for this; FSR 4 takes none.) So their draws are held back while the world view is
// drawn, with a copy of the device's state and of the vertices and indices they read, and
// drawn once it is through the scaler and at the window's size, with the view model: at
// the window's pixels, against the depth brought up with the picture (rain_draw_held, from
// pass).
@interface BLRainDraw : NSObject {
@public
    struct d3d_state s;
    uint32_t type, min_index, nverts, start, count;
    int32_t base_vertex;
    int indexed;
    struct stream_src src[16];  // each stream's vertices from `first` (copies, as for dynamic buffers)
    NSData *indices;
    int held;  // the objects in `s` have a reference of ours, so the game's releases cannot free them
}
@end

// Adds or drops a reference to each object a state points at.
static void state_refs(struct d3d_state *s, uint32_t (*f)(struct obj *))
{
    struct obj **all[] = {s->texture, s->stream, s->render_target};
    int n[] = {20, 16, 4};
    for (int k = 0; k < 3; k++)
        for (int i = 0; i < n[k]; i++)
            if (all[k][i]) f(all[k][i]);
    struct obj *one[] = {s->indices, s->vdecl, s->vs, s->ps, s->depth_stencil, s->back_buffer, s->auto_depth};
    for (int i = 0; i < 7; i++)
        if (one[i]) f(one[i]);
}

@implementation BLRainDraw
- (void)dealloc
{
    if (held) state_refs(&s, obj_release);
}
@end
static int rain_drawn, rain_lit, rain_dropped;  // frames of the last 100 (logged from present)

// The falling drop's picture (particles/dropletfast) is 5x25 texels of the rain sheet,
// blurred and blocky when a drop is near. The sheet is drawn from a copy 4 times the size
// (its `hires`, made once when the game writes it): the sheet brought up smoothly, and in
// the drop's place the same shape drawn finer: a soft streak (across it, a bell RAIN_SIGMA
// of the quad's width), fading in from its tail (the top) and out again at its head, a
// little brighter towards the head. The game adds the rain's colour to the picture and
// does not use the texture's alpha for it, so the shape is in the colour as well: red and
// green are the brightness times the shape, and blue is 0, which tells the rain shader
// (ps_rain_light) it is the drop.
static id<MTLTexture> rain_sheet_hires(struct obj *sheet)
{
    enum { K = 4, KEPT = 4 };
    uint32_t sw = sheet->width, sh = sheet->height, w = sw * K, h = sh * K, pitch = sheet->subs[0]->pitch;
    const uint8_t *src = bl_g2h(sheet->subs[0]->mem);
    // The game packs its sheets afresh as particle systems come and go, often to the same
    // pixels: the last few copies are kept by what the sheet holds and where its drop is.
    static uint64_t kept_key[KEPT];
    static id<MTLTexture> kept[KEPT];
    static int kept_next;
    uint64_t key = bl_tex_key(sw, sh, sheet->format, src, pitch) ^
                   ((uint64_t)sheet->rain_drop[0] << 40 | (uint64_t)sheet->rain_drop[1] << 20 | sheet->rain_flip) * 0x9e3779b97f4a7c15ull;
    for (int i = 0; i < KEPT; i++)
        if (kept[i] && kept_key[i] == key) return kept[i];
    float *f = malloc((size_t)w * h * 4 * sizeof *f), *g = malloc((size_t)w * h * sizeof *g);
    uint8_t *px = malloc((size_t)w * h * 4);
    if (!f || !g || !px) return free(f), free(g), free(px), nil;
    // Row by row across the cores; each level is worked out exactly as one pass would.
    dispatch_apply(h, DISPATCH_APPLY_AUTO, ^(size_t y) {  // the sheet, brought up smoothly (BGRA as it is)
        float fy = fmaxf((y + 0.5f) / K - 0.5f, 0);
        uint32_t y0 = (uint32_t)fy, y1 = y0 + 1 < sh ? y0 + 1 : y0;
        float ay = fy - y0;
        for (uint32_t x = 0; x < w; x++) {
            float fx = fmaxf((x + 0.5f) / K - 0.5f, 0);
            uint32_t x0 = (uint32_t)fx, x1 = x0 + 1 < sw ? x0 + 1 : x0;
            float ax = fx - x0;
            for (int c = 0; c < 4; c++) {
                float t0 = src[y0 * pitch + x0 * 4 + c] * (1 - ax) + src[y0 * pitch + x1 * 4 + c] * ax;
                float t1 = src[y1 * pitch + x0 * 4 + c] * (1 - ax) + src[y1 * pitch + x1 * 4 + c] * ax;
                f[((size_t)y * w + x) * 4 + c] = (t0 * (1 - ay) + t1 * ay) / 255;
            }
        }
    });
    uint32_t dx0 = sheet->rain_drop[0] * K, dy0 = sheet->rain_drop[1] * K, dw = sheet->rain_drop[2] * K, dh = sheet->rain_drop[3] * K;
    for (uint32_t j = 0; j < dh; j++)  // the finer drop in the drop's place
        for (uint32_t i = 0; i < dw; i++) {
            float v = (j + 0.5f) / dh, dx = (i + 0.5f) / dw - 0.5f, sg = RAIN_SIGMA;
            float in = fminf(v / 0.55f, 1), out = fminf(fmaxf((v - 0.8f) / 0.2f, 0), 1);
            float a = in * in * (3 - 2 * in) * (1 - out * out * (3 - 2 * out));
            float across = expf(-dx * dx / (2 * sg * sg)), gl = 0.45f + 0.25f * v;
            uint32_t y = dy0 + (sheet->rain_flip ? dh - 1 - j : j);
            float *o = f + ((size_t)y * w + dx0 + i) * 4;
            o[0] = 0, o[1] = o[2] = gl * a * across, o[3] = a * across;  // no blue: the rain shader's mark of a drop
        }
    uint32_t levels = 1;
    while ((w >> levels) || (h >> levels)) levels++;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:w height:h mipmapped:YES];
    d.mipmapLevelCount = levels;
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [mtl newTextureWithDescriptor:d];
    for (uint32_t l = 0; l < levels && t; l++) {
        uint32_t lw = w, lh = h, nw = w > 1 ? w / 2 : 1, nh = h > 1 ? h / 2 : 1;
        float *cf = f, *nf = g;
        dispatch_apply(lh, DISPATCH_APPLY_AUTO, ^(size_t y) {
            for (size_t i = y * lw * 4; i < (y + 1) * lw * 4; i++) px[i] = (uint8_t)lroundf(fminf(fmaxf(cf[i], 0), 1) * 255);
        });
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:l withBytes:px bytesPerRow:w * 4];
        dispatch_apply(nh, DISPATCH_APPLY_AUTO, ^(size_t y) {  // the next level: 2x2 averages, into the other buffer
            for (uint32_t x = 0; x < nw; x++)
                for (int c = 0; c < 4; c++) {
                    uint32_t x0 = 2 * x, y0 = 2 * (uint32_t)y, x1 = x0 + 1 < lw ? x0 + 1 : x0, y1 = y0 + 1 < lh ? y0 + 1 : y0;
                    nf[((size_t)y * nw + x) * 4 + c] = (cf[((size_t)y0 * lw + x0) * 4 + c] + cf[((size_t)y0 * lw + x1) * 4 + c] +
                                                        cf[((size_t)y1 * lw + x0) * 4 + c] + cf[((size_t)y1 * lw + x1) * 4 + c]) / 4;
                }
        });
        f = nf, g = cf, w = nw, h = nh;
    }
    free(f), free(g), free(px);
    if (t) kept_key[kept_next] = key, kept[kept_next] = t, kept_next = (kept_next + 1) % KEPT;
    return t;
}

// The rain sheet a draw reads (wet_rain_sheet), or NULL.
static struct obj *rain_sheet(struct d3d_state *s)
{
    uint32_t mask = s->ps ? shader_of(s->ps)->info.sampler_mask : 1;
    for (int i = 0; i < 8; i++)
        if ((mask & (1u << i)) && s->texture[i] && s->texture[i]->type == OBJ_TEXTURE && s->texture[i]->rain)
            return s->texture[i];
    return NULL;
}

// A draw's first texture coordinate pair (FLOAT2), or NULL.
static const struct element *rain_coord(const struct element *el, int nel)
{
    for (int i = 0; i < nel; i++)
        if (el[i].usage == 5 && el[i].index == 0 && el[i].type == 1 && el[i].stream < 16) return &el[i];
    return NULL;
}

// What of the rain a draw from the rain sheet is, by where its vertex `first` reads the
// sheet: 1 when any of its vertices [first, first + nv) reads the drop or the splash ring.
// The game draws a frame's particles of one sheet together, drops, splashes and the mist's
// puffs mixed in depth order, so a draw is the rain's as a whole or not at all.
static int rain_kind(struct d3d_state *s, struct obj *sheet, const struct element *tc, uint32_t first, uint32_t nv)
{
    struct obj *vb = s->stream[tc->stream];
    uint32_t stride = s->stream_stride[tc->stream];
    if (!vb) return 0;
    const uint16_t *r[2] = {sheet->rain_drop, sheet->rain_ring};
    for (uint32_t i = 0; i < nv; i++) {
        uint64_t at = (uint64_t)s->stream_offset[tc->stream] + (uint64_t)(first + i) * stride + tc->offset;
        if (at + 8 > vb->size) return 0;
        float uv[2];
        memcpy(uv, (const uint8_t *)bl_g2h(vb->mem) + at, 8);
        float x = uv[0] * sheet->width, y = uv[1] * sheet->height;
        for (int k = 0; k < 2; k++)
            if (r[k][2] && x >= r[k][0] - 1.0f && x <= r[k][0] + r[k][2] + 1.0f && y >= r[k][1] - 1.0f &&
                y <= r[k][1] + r[k][3] + 1.0f)
                return 1;
    }
    return 0;
}

// A number in [0, 1) from a drop's own number h and k.
static float rain_rand(uint32_t h, uint32_t k)
{
    h ^= k * 0x9E3779B9u;
    h ^= h >> 16, h *= 0x7FEB352Du, h ^= h >> 15, h *= 0x846CA68Bu, h ^= h >> 16;
    return (float)(h >> 8) / 16777216.0f;
}

// The falling drops of a held draw (quads, 6 indices of 4 vertices, reading the drop's place
// on the sheet), each made its own by a number from where it falls (its head's place across
// the ground to 8 units, which stays the same as it falls): 0.55 to 1.65 times as long, 0.5
// to 1.2 times as wide and 0.35 to 0.8 times as strong. A drop is never drawn thinner than
// RAIN_MIN_PX pixels across its middle on screen (a thinner streak breaks into steps and
// flickers): it is widened to that and made fainter instead, by the square root of as much
// (most drops are 4 to 15 times thinner than that; fainter by all of it, they would be gone). Each also gets
// RAIN_COPIES copies half as strong within 30 units across and 60 up or down, so the rain
// is denser with fainter streaks. Last, all of them lean with a light, steady wind: a drop is moved across
// by RAIN_WIND for each unit it is below the camera, so it falls at a slant and its streak
// leans the same way. cp and ix: the draw's vertices (from vertex min_index on, nv of them)
// and indices, copies the copies are added to. Returns the quads added. A draw whose
// drops cannot be read this way is left as it is.
enum { RAIN_COPIES = 4 };
#define RAIN_MIN_PX 2.2f
static const float RAIN_WIND[2] = {0.07f, 0.03f};
static uint32_t rain_vary(struct obj *sheet, const struct element *el, int nel, const struct element *tc,
                          NSMutableData *__strong cp[16], const uint32_t stride[16], uint32_t nv, uint32_t min_index,
                          NSMutableData *ix, uint32_t isz)
{
    const struct element *pe = NULL, *ce = NULL;
    for (int i = 0; i < nel; i++) {
        if (el[i].usage == 0 && el[i].index == 0 && el[i].type == 2 && el[i].stream < 16) pe = &el[i];
        if (el[i].usage == 10 && el[i].index == 0 && el[i].type == 4 && el[i].stream < 16) ce = &el[i];
    }
    if (!pe || !ix || !cp[pe->stream] || !cp[tc->stream]) {
        LOG_ONCE("[metal] rain: drops not varied (no float3 position or no indices)\n");
        return 0;
    }
    for (int b = 0; b < 16; b++)
        if (cp[b] && cp[b].length < (NSUInteger)nv * stride[b]) return 0;
    uint32_t ni = (uint32_t)(ix.length / isz);
    uint8_t *ib = ix.mutableBytes;
    if (ni % 6) return 0;
#define IX(i) (isz == 4 ? ((const uint32_t *)ib)[i] : ((const uint16_t *)ib)[i])
    uint8_t *vb[16] = {0};
    for (int b = 0; b < 16; b++) vb[b] = cp[b] ? cp[b].mutableBytes : NULL;
#define AT(e, v) (vb[(e)->stream] + (size_t)(v) * stride[(e)->stream] + (e)->offset)
    const float dx0 = sheet->rain_drop[0], dy0 = sheet->rain_drop[1], dw = sheet->rain_drop[2], dh = sheet->rain_drop[3];
    struct drop { uint32_t u[4], g; };  // its vertices, and its group of 6 indices
    uint32_t nq = ni / 6, ndrop = 0;
    struct drop *q = malloc(sizeof *q * (nq ? nq : 1));
    if (!q) return 0;
    for (uint32_t g = 0; g < nq; g++) {
        uint32_t u[4], n = 0, ok = 1;
        for (int j = 0; j < 6 && ok; j++) {
            uint32_t i = IX(6 * g + j);
            if (i < min_index || i - min_index >= nv) ok = 0;
            uint32_t v = i - min_index, seen = 0;
            for (uint32_t k = 0; k < n; k++) seen |= u[k] == v;
            if (ok && !seen) {
                if (n == 4) ok = 0;
                else u[n++] = v;
            }
        }
        if (!ok || n != 4) continue;
        for (int j = 0; j < 4 && ok; j++) {
            float uv[2];
            memcpy(uv, AT(tc, u[j]), 8);
            float x = uv[0] * sheet->width, y = uv[1] * sheet->height;
            ok = x >= dx0 - 1 && x <= dx0 + dw + 1 && y >= dy0 - 1 && y <= dy0 + dh + 1;
        }
        if (ok) memcpy(q[ndrop].u, u, sizeof u), q[ndrop++].g = g;
    }
    uint64_t room = isz == 2 ? 65536 - (uint64_t)min_index : UINT32_MAX - (uint64_t)min_index;
    int copies = (uint64_t)nv + (uint64_t)ndrop * RAIN_COPIES * 4 <= room ? RAIN_COPIES : 0;
    uint32_t added = 0, nvn = nv, nin = ni;
    if (copies) {  // room for every copy at once, trimmed to what was used at the end
        for (int b = 0; b < 16; b++)
            if (cp[b]) cp[b].length += (NSUInteger)ndrop * copies * 4 * stride[b], vb[b] = cp[b].mutableBytes;
        ix.length += (NSUInteger)ndrop * copies * 6 * isz, ib = ix.mutableBytes;
    }
    float sh = layer ? (float)layer.drawableSize.height : 0;
    for (uint32_t d = 0; d < ndrop; d++) {
        // its head (the fuller end) and tail
        float P[4][3], H[3] = {0}, T[3] = {0};
        int head[4], nh = 0;
        for (int j = 0; j < 4; j++) {
            float uv[2];
            memcpy(P[j], AT(pe, q[d].u[j]), 12), memcpy(uv, AT(tc, q[d].u[j]), 8);
            float vn = (uv[1] * sheet->height - dy0) / dh;
            head[j] = (sheet->rain_flip ? 1 - vn : vn) > 0.5f, nh += head[j];
        }
        if (nh != 2) continue;
        for (int j = 0; j < 4; j++)
            for (int k = 0; k < 3; k++) (head[j] ? H : T)[k] += 0.5f * P[j][k];
        uint32_t h = (uint32_t)(int32_t)floorf(H[0] / 8) * 73856093u ^ (uint32_t)(int32_t)floorf(H[1] / 8) * 19349663u;
        // a pixel's size at the drop, and the drop's width across its middle at wid 1
        float half = 0, dist = 0;
        for (int k = 0; k < 3; k++) {
            float a = P[0][k] - (head[0] ? H : T)[k], c = H[k] - frame_cam[k];
            half += a * a, dist += c * c;
        }
        float px = sh > 0 && view_proj.p11 > 0 ? 2 * sqrtf(dist) / (view_proj.p11 * sh) : 0;
        float seen = 2 * sqrtf(half) * 2.355f * RAIN_SIGMA;
        // the copies first, from the drop as the game left it; the drop itself last (c 0)
        for (int c = copies; c >= 0; c--) {
            float len = 0.55f + 1.1f * rain_rand(h, 8 * c + 1), wid = 0.5f + 0.7f * rain_rand(h, 8 * c + 2);
            float str = 0.35f + 0.45f * rain_rand(h, 8 * c + 3), off[3] = {0, 0, 0};
            uint32_t at[4];
            if (seen * wid > 0 && seen * wid < RAIN_MIN_PX * px) {
                float k = RAIN_MIN_PX * px / (seen * wid);
                wid *= k, str /= sqrtf(k);
            }
            if (c) {
                str *= 0.5f;
                off[0] = 60 * (rain_rand(h, 8 * c + 4) - 0.5f), off[1] = 60 * (rain_rand(h, 8 * c + 5) - 0.5f);
                off[2] = 120 * (rain_rand(h, 8 * c + 6) - 0.5f);
                for (int b = 0; b < 16; b++)  // its four vertices, as the drop's
                    if (vb[b])
                        for (int j = 0; j < 4; j++)
                            memcpy(vb[b] + (size_t)(nvn + j) * stride[b], vb[b] + (size_t)q[d].u[j] * stride[b], stride[b]);
                for (int j = 0; j < 4; j++) at[j] = nvn + (uint32_t)j;
                for (int j = 0; j < 6; j++) {  // the drop's two triangles, on the copy's vertices
                    uint32_t v = IX(6 * q[d].g + j) - min_index, k = 0;
                    while (k < 3 && q[d].u[k] != v) k++;
                    uint32_t i = min_index + at[k];
                    if (isz == 4) ((uint32_t *)ib)[nin++] = i;
                    else ((uint16_t *)ib)[nin++] = (uint16_t)i;
                }
                nvn += 4, added++;
            } else
                memcpy(at, q[d].u, sizeof at);
            for (int j = 0; j < 4; j++) {
                const float *E = head[j] ? H : T;
                float p[3];
                for (int k = 0; k < 3; k++) {
                    float end = head[j] ? H[k] : H[k] + (T[k] - H[k]) * len;
                    p[k] = end + (P[j][k] - E[k]) * wid + off[k];
                }
                memcpy(AT(pe, at[j]), p, 12);
                if (ce) {  // D3DCOLOR: colour and alpha, as the game adds the colour
                    uint8_t *b = AT(ce, at[j]);
                    for (int k = 0; k < 4; k++) b[k] = (uint8_t)lroundf(b[k] * str);
                }
            }
        }
    }
    // the wind, on every drop and copy
    for (uint32_t d = 0; d < ndrop; d++)
        for (int j = 0; j < 4; j++) {
            float *p = (float *)AT(pe, q[d].u[j]);
            float below = frame_cam[2] - p[2];
            p[0] += RAIN_WIND[0] * below, p[1] += RAIN_WIND[1] * below;
        }
    for (uint32_t v = nv; v < nvn; v++) {
        float *p = (float *)AT(pe, v);
        float below = frame_cam[2] - p[2];
        p[0] += RAIN_WIND[0] * below, p[1] += RAIN_WIND[1] * below;
    }
#undef IX
#undef AT
    for (int b = 0; b < 16; b++)
        if (cp[b]) cp[b].length = (NSUInteger)nvn * stride[b];
    ix.length = (NSUInteger)nin * isz;
    free(q);
    LOG_ONCE("[metal] rain: %u drops varied, %u copies added\n", ndrop, added);
    return added;
}

// 1 when the draw is the rain's in the world view, kept for later.
static int rain_hold(struct d3d_state *s, uint32_t type, int32_t base_vertex, uint32_t min_index, uint32_t nverts,
                     uint32_t start, uint32_t count, int indexed)
{
    struct obj *sheet = rain_now || !count || !s->render_target[0] ? NULL : rain_sheet(s);
    if (!sheet) return 0;
    struct element el[64];
    int nel = vertex_elements(s, el, 64);
    const struct element *tc = rain_coord(el, nel);
    uint32_t first = indexed ? (uint32_t)base_vertex + min_index : (uint32_t)base_vertex;
    uint32_t nv = indexed ? nverts : type == 6 ? count + 2 : index_count(type, count);
    if (!tc || !rain_kind(s, sheet, tc, first, nv)) return 0;
    if (view_state != 1 || s->render_target[0] != s->back_buffer) {
        LOG_ONCE("[metal] rain: a draw not held (world view state %d, on the back buffer %d)\n", view_state,
                 s->render_target[0] == s->back_buffer);
        return 0;
    }
    if (indexed && !s->indices) return 0;
    BLRainDraw *r = [BLRainDraw new];
    r->s = *s;
    r->type = type, r->base_vertex = base_vertex, r->min_index = min_index, r->nverts = nverts;
    r->start = start, r->count = count, r->indexed = indexed;
    NSMutableData *cp[16] = {nil};
    uint32_t stride[16] = {0};
    for (int i = 0; i < nel; i++) {
        int b = el[i].stream;
        if (b >= 16 || cp[b]) continue;
        struct obj *vb = s->stream[b];
        if (!vb) return 0;
        stride[b] = s->stream_stride[b];
        uint64_t at = (uint64_t)s->stream_offset[b] + (uint64_t)first * stride[b], len = (uint64_t)nv * stride[b];
        if (at > vb->size) at = vb->size, len = 0;
        if (at + len > vb->size) len = vb->size - at;
        cp[b] = [NSMutableData dataWithBytes:(const uint8_t *)bl_g2h(vb->mem) + at length:len];
    }
    NSMutableData *ix = nil;
    uint32_t isz = indexed && s->indices->format == 102 ? 4 : 2;
    if (indexed) {
        uint64_t at = (uint64_t)start * isz, len = (uint64_t)index_count(type, count) * isz;
        if (at + len > s->indices->size) return 0;
        ix = [NSMutableData dataWithBytes:(const uint8_t *)bl_g2h(s->indices->mem) + at length:len];
    }
    if (type == 4) {
        uint32_t added = rain_vary(sheet, el, nel, tc, cp, stride, nv, min_index, ix, isz);
        r->count += 2 * added, r->nverts += 4 * added;
    }
    for (int b = 0; b < 16; b++)
        if (cp[b]) {
            r->src[b].stride = stride[b];
            r->src[b].buf = upload(cp[b].bytes, cp[b].length ? cp[b].length : 4, &r->src[b].offset);
        }
    r->indices = ix;
    state_refs(&r->s, obj_addref), r->held = 1;
    if (!rain_held) rain_held = [NSMutableArray new];
    [rain_held addObject:r];
    return 1;
}

static void rain_draw_held(void)
{
    if (rain_now || !rain_held.count) return;
    LOG_ONCE("[metal] rain: %lu draws after the upscaler\n", (unsigned long)rain_held.count);
    NSArray<BLRainDraw *> *held = rain_held;
    rain_held = nil;
    rain_drawn++, rain_lit += hdr_world && hdr_world_frame == frames;
    for (BLRainDraw *r in held) {
        rain_now = r;
        // Indexed draws read their indices from the copy, at 0.
        render_draw(&r->s, r->type, r->base_vertex, r->min_index, r->nverts, r->indexed ? 0 : r->start, r->count, r->indexed);
    }
    rain_now = nil;
}

#include "planar_test.inc"  // planar reflections test

void d3d_render_draw(struct d3d_state *s, uint32_t type, int32_t base_vertex, uint32_t min_index, uint32_t nverts,
                     uint32_t start, uint32_t count, int indexed, uint32_t unused0, uint32_t unused1)
{
    (void)unused0, (void)unused1;
    ensure_device();
    if (rain_hold(s, type, base_vertex, min_index, nverts, start, count, indexed)) return;
    struct hair_swap *hs = NULL;
    struct prop_swap *ps = NULL;
    if (indexed && type == 4) {
        struct element el[64];
        int nel = vertex_elements(s, el, 64);
        // Unreal's play mode: a model's strip, or a brush entity's faces, are Unreal's to draw
        // (where they are noted when drawn into the picture, not into shadows or reflections).
        int strip = ue_play() ? ue_strip_for(s, el, nel, start, count, base_vertex) : -1;
        if (strip >= 0) {
            if (s->render_target[0] == s->back_buffer) {
                int run = ue_scene_note(strip, (const uint32_t (*)[4])s->vs_f);
                if (run >= 0 && ue_scene_streamed(strip)) ue_face_capture(s, el, nel, start, count, base_vertex, strip, run);
            }
            draws++, frame_draws++;
            return;
        }
        if (ue_play() && ue_face_for(s, el, nel, start, count, base_vertex)) {  // a face, shaped by the game
            draws++, frame_draws++;
            return;
        }
        int brush = ue_play() ? ue_brush_for(s, el, nel, start, base_vertex) : -1;  // and a brush entity's
        if (brush >= 0) {
            if (s->render_target[0] == s->back_buffer) ue_scene_note_brush(brush, (const uint32_t (*)[4])s->vs_f);
            draws++, frame_draws++;
            return;
        }
        hs = hair_swap_for(s, el, nel, start, count, base_vertex);
        if (!hs && (ps = char_swap_for(s, el, nel, start, count, base_vertex)) && !ps->nidx) {
            draws++, frame_draws++;  // a draw of a rebuilt character with none of it left
            return;
        }
        // a door remodelled keeps the lighting pass of the flat door it stands for, and
        // remodelled map faces that of the faces they stand for
        if (!hs && !ps && (ps = brush_swap_for(s, el, nel, start, count, base_vertex)))
            lightmap_draw = lightmap_for(s, el, nel, start, count, base_vertex), draw_brush_remodelled = 1;
        if (!hs && !ps && (ps = face_swap_for(s, el, nel, start, count, base_vertex)))
            lightmap_draw = lightmap_for(s, el, nel, start, count, base_vertex), draw_brush_remodelled = 1;
        if (!hs && !ps) ps = remodel_swap_for(s, el, nel, start, count, base_vertex);
        draw_remodelled = ps != NULL;
        if (!hs && !ps) ps = prop_swap_for(s, el, nel, start, count, base_vertex);
        if (!hs && !ps) lightmap_draw = lightmap_for(s, el, nel, start, count, base_vertex);
    }
    lightmap_note_missed(s);
    if (!hs) {
        prop_swap = ps;
        render_draw(s, type, base_vertex, min_index, nverts, start, count, indexed);
        prop_swap = NULL, lightmap_draw = NULL, draw_remodelled = 0, draw_brush_remodelled = 0;
        return;
    }
    if (!hs->nidx) {  // nothing of it kept
        draws++, frame_draws++;
        return;
    }
    // Strips: over the game's own hair (a base where they leave gaps), alpha-tested and
    // blended as hair (both sides), whatever the game set.
    if (hs->vb && hs->base_ib) {
        // The base pushed a little behind, as the strips lie on it (the fringe's on its locks).
        struct hair_swap base = {.ib = hs->base_ib, .nidx = hs->nbase_idx, .base_tex = hs->base_tex, .base_vb = hs->base_vb};
        uint32_t *rs = s->rs, bias[2] = {rs[195], rs[175]};
        float b = 64.0f / 16777215.0f, sl = 2.0f;
        memcpy(&rs[195], &b, 4), memcpy(&rs[175], &sl, 4);
        hair_swap = &base;
        if (base.nidx) render_draw(s, type, base_vertex, min_index, nverts, start, count, indexed);
        hair_swap = NULL;
        rs[195] = bias[0], rs[175] = bias[1];
    } else if (hs->vb)
        render_draw(s, type, base_vertex, min_index, nverts, start, count, indexed);
    // The game's own triangles kept as they were (Jeanette's fringe): its vertices, texture
    // and states, only those triangles.
    if (hs->own_ib) {
        struct hair_swap own = {.ib = hs->own_ib, .nidx = hs->nown_idx, .base_vb = hs->own_vb, .sway_buf = hs->sway_buf};
        hair_swap = &own;
        render_draw(s, type, base_vertex, min_index, nverts, start, count, indexed);
        hair_swap = NULL;
    }
    uint32_t *rs = s->rs, saved[5] = {rs[15], rs[24], rs[25], rs[27], rs[22]};
    if (hs->vb) rs[15] = 1, rs[24] = 0x60, rs[25] = 7, rs[27] = 0, rs[22] = 1;
    hair_swap = hs;
    render_draw(s, type, base_vertex, min_index, nverts, start, count, indexed);
    hair_swap = NULL;
    rs[15] = saved[0], rs[24] = saved[1], rs[25] = saved[2], rs[27] = saved[3], rs[22] = saved[4];
}

static int invert4d(const double m[4][4], double out[4][4]);

// The model matrix a draw's constants imply (rows): its model-view-projection (c4..c7)
// with the view-projection (c8..c11) taken off, as Source sets both for every draw, and
// brushes and static props use the first alone.
static int motion_model(const float (*c)[4], double m[4][4])
{
    double vp[4][4], inv[4][4];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) vp[i][j] = c[8 + i][j];
    if (!invert4d(vp, inv)) return 0;
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) m[i][j] = inv[i][0] * c[4][j] + inv[i][1] * c[5][j] + inv[i][2] * c[6][j] + inv[i][3] * c[7][j];
    return 1;
}

// A world view draw (BLMotionDraw) once bound: its constants kept for the next frame, and
// it is drawn again in taa_motion when last frame had the same draw and it is skinned or
// moved. A skinned draw whose first bone moved more than 64 units since then is taken for
// another of the same model. A rigid draw is matched to the nearest of last frame's draws
// of its model, and has moved when that one is turned by more than about 0.06 degrees or
// shifted more than 0.1 units from it (the camera alone leaves it as it was, up to
// rounding), but not more than 64.
static void motion_keep(struct d3d_state *s, BLMotionDraw *m, uint32_t start, uint32_t count, int32_t base_vertex)
{
    if (!motion_seen) motion_seen = [NSMutableDictionary new], motion_count = [NSMutableDictionary new];
    struct {
        uint64_t vs, vb, ib, hair;
        uint32_t offset, start, count, n;
        int32_t base;
    } key = {m->vs->serial, (uint64_t)(uintptr_t)s->stream[0], (uint64_t)(uintptr_t)s->indices, (uint64_t)(uintptr_t)hair_swap,
             s->stream_offset[0], start, count, 0, base_vertex};
    NSData *kd = [NSData dataWithBytes:&key length:sizeof key];
    if (m->rigid) {
        double ma[4][4];
        if (!motion_model(m->c.bytes, ma)) return;
        if (!rigid_seen) rigid_seen = [NSMutableDictionary new];
        NSMutableArray<NSData *> *now = rigid_seen[kd];
        if (!now) rigid_seen[kd] = now = [NSMutableArray new];
        [now addObject:m->c];
        [now addObject:[NSData dataWithBytes:ma length:sizeof ma]];
        NSArray<NSData *> *was = rigid_last[kd];
        NSData *cp = nil;
        double shift = 64.0 * 64.0, turn = 0;
        for (NSUInteger i = 0; i + 1 < was.count; i += 2) {
            const double(*mb)[4] = was[i + 1].bytes;
            double d = 0, t = 0;
            for (int r = 0; r < 3; r++) {
                for (int c = 0; c < 3; c++) t = fmax(t, fabs(ma[r][c] - mb[r][c]));
                d += (ma[r][3] - mb[r][3]) * (ma[r][3] - mb[r][3]);
            }
            if (d < shift) cp = was[i], shift = d, turn = t;
        }
        if (!cp || (turn <= 1e-3 && shift <= 0.1 * 0.1)) return;
        m->cp = cp;
        if (!motion_draws) motion_draws = [NSMutableArray new];
        [motion_draws addObject:m];
        return;
    }
    key.n = (uint32_t)motion_count[kd].unsignedIntValue;
    motion_count[kd] = @(key.n + 1);
    kd = [NSData dataWithBytes:&key length:sizeof key];
    motion_seen[kd] = m->c;
    NSData *cp = motion_last[kd];
    if (!cp) return;
    const float(*a)[4] = m->c.bytes, (*b)[4] = cp.bytes;
    float dx = a[48][3] - b[48][3], dy = a[49][3] - b[49][3], dz = a[50][3] - b[50][3];
    if (dx * dx + dy * dy + dz * dz > 64.0f * 64.0f) return;
    m->cp = cp;
    if (!motion_draws) motion_draws = [NSMutableArray new];
    [motion_draws addObject:m];
}

static void render_draw(struct d3d_state *s, uint32_t type, int32_t base_vertex, uint32_t min_index, uint32_t nverts,
                        uint32_t start, uint32_t count, int indexed)
{
    ensure_device();
    if (lamps_skip(s)) return;
    draws++, frame_draws++;
    log_draw(s, indexed ? "drawindexed" : "draw", type, count);
    if (draw_stats && (long)frames >= draw_stats_frame && (long)frames < draw_stats_frame + draw_stats_count)
        fprintf(stderr, "[drawsrc] f%lu #%lu vb %#x+%u ib %#x start %u base %d min %u n %u vs %#x c11 %g %g %g %g zw %u at %g %g %g\n", frames,
                draws, s->stream[0] ? s->stream[0]->guest : 0, s->stream_offset[0], s->indices ? s->indices->guest : 0, start,
                base_vertex, min_index, nverts, s->vs ? s->vs->guest : 0, u2f(s->vs_f[11][0]), u2f(s->vs_f[11][1]),
                u2f(s->vs_f[11][2]), u2f(s->vs_f[11][3]), s->rs[14], u2f(s->vs_f[48][3]), u2f(s->vs_f[49][3]),
                u2f(s->vs_f[50][3]));  // at: the model's place, or its first bone's (c48..c50's w)
    if (!s->render_target[0] || !count) return;
    // Hair strands: their points, in the world view only (hair_run draws them).
    int strands = hair_swap && hair_swap->strand;
    if (strands && (view_state != 1 || s->render_target[0] != s->back_buffer)) return;
    struct element el[64];
    int nel = vertex_elements(s, el, 64);
    post_before_draw(s, el, nel);
    hair_before_draw(s);
    flush_sampled_clears(s);
    BLRender *e = pass(s);
    struct pipe_key k;
    draw_prims = count;
    draw_tess = env_tess > 1 && env_round && env_tess_round > 0 && indexed && type == 4 && count <= TESS_MAX_PATCHES && s->indices && !hair_swap && !prop_swap;
    int ok = setup_draw(s, e, strands ? 1 : type, el, nel, &k);
    draw_tess = 0;
    if (!ok) return;
    if (env_tex_stats && (long)frames == draw_stats_frame) {
        // debugging: brightness of each plain 32-bit texture the frame samples, once per texture
        static void *seen[256];
        static int nseen;
        for (int i = 0; i < 8; i++) {
            struct obj *t = s->texture[i];
            if (!t || t->type != OBJ_TEXTURE || (t->usage & 1) || t->format != 21) continue;
            int known = 0;
            for (int j = 0; j < nseen; j++) known |= seen[j] == t;
            if (known || nseen == 256) continue;
            seen[nseen++] = t;
            const uint8_t *px = bl_g2h(t->subs[0]->mem);
            unsigned long sum[3] = {0}, n = 0, sat = 0;
            for (uint32_t y = 0; y < t->height; y++)
                for (uint32_t x = 0; x < t->width; x++, n++) {
                    const uint8_t *q = px + y * t->subs[0]->pitch + x * 4;
                    for (int c = 0; c < 3; c++) sum[c] += q[c];
                    sat += q[0] == 255 && q[1] == 255 && q[2] == 255;
                }
            fprintf(stderr, "[texstats] draw %lu stage %d %ux%u mem %#x mean bgr %lu %lu %lu, white %lu of %lu\n", draws, i,
                    t->width, t->height, t->subs[0]->mem, sum[0] / n, sum[1] / n, sum[2] / n, sat, n);
        }
    }
    const char *dd = env_draw_dump;
    static int dumped_by_prims;
    static int dumped_shadow, dumped_caster, dumped_lightmap;
    int dump = dd && !strcmp(dd, "lightmap") ? (long)frames == draw_stats_frame && lightmap_missed && !dumped_lightmap++
             : dd && !strcmp(dd, "shadow")
                   ? (long)frames == draw_stats_frame &&
                         ((draw_reads_atlas(s) && !dumped_shadow++) ||
                          (s->render_target[0] && s->render_target[0]->owner == shadow_atlas && !dumped_caster++))
                   :
               dd && (dd[0] == 'p' ? (long)frames == draw_stats_frame &&
                                         (uint32_t)atol(dd + 1) == count &&
                                         ++dumped_by_prims == (strchr(dd, ':') ? atoi(strchr(dd, ':') + 1) : 1)
                                   : listed(dd, draws));
    if (dump) {
        fprintf(stderr, "[dump] draw %lu: base %d min %u nverts %u start %u prims %u\n", draws, base_vertex, min_index,
                nverts, start, count);
        for (int i = 0; i < nel; i++)
            fprintf(stderr, "[dump]   element stream %u offset %u type %u usage %u index %u\n", el[i].stream,
                    el[i].offset, el[i].type, el[i].usage, el[i].index);
        for (int b = 0; b < 2; b++)
            if (s->stream[b]) {
                const float *f = (const float *)((const uint8_t *)bl_g2h(s->stream[b]->mem) + s->stream_offset[b] +
                                                 (size_t)(base_vertex + (int32_t)min_index) * s->stream_stride[b]);
                for (uint32_t v = 0; v < 4 && v < nverts; v++) {
                    fprintf(stderr, "[dump]   s%d v%u:", b, v);
                    for (uint32_t j = 0; j < s->stream_stride[b] / 4 && j < 12; j++)
                        fprintf(stderr, " %g", f[v * s->stream_stride[b] / 4 + j]);
                    fprintf(stderr, "\n");
                }
            }
        // With BL_DUMP_DIR, the draw's whole mesh as the game gave it: stream 0's vertices it
        // reads (from base + min) and its indices, for looking at offline.
        if (env_dump_dir && indexed && s->indices && s->indices->mem && s->stream[0] && s->stream[0]->mem) {
            struct obj *ibo = s->indices;
            uint32_t isz = ibo->format == 102 ? 4 : 2, stride = s->stream_stride[0];
            char path[1024];
            snprintf(path, sizeof path, "%s/draw_%lu_mesh.bin", env_dump_dir, draws);
            FILE *mf = fopen(path, "wb");
            if (mf && (uint64_t)(start + count * 3) * isz <= ibo->size) {
                uint32_t head[5] = {nverts, stride, count, isz, (uint32_t)((int32_t)min_index)};
                fwrite(head, 4, 5, mf);
                fwrite((const uint8_t *)bl_g2h(s->stream[0]->mem) + s->stream_offset[0] +
                           (size_t)(base_vertex + (int32_t)min_index) * stride,
                       stride, nverts, mf);
                fwrite((const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz, isz, (size_t)count * 3, mf);
            }
            if (mf) fclose(mf);
        }
        for (int i = 0; i < 96; i++)
            fprintf(stderr, "[dump]   c%d = %g %g %g %g\n", i, u2f(s->vs_f[i][0]), u2f(s->vs_f[i][1]),
                    u2f(s->vs_f[i][2]), u2f(s->vs_f[i][3]));
        for (int i = 0; i < 32; i++)
            fprintf(stderr, "[dump]   pc%d = %g %g %g %g\n", i, u2f(s->ps_f[i][0]), u2f(s->ps_f[i][1]),
                    u2f(s->ps_f[i][2]), u2f(s->ps_f[i][3]));
        fprintf(stderr, "[dump]   blend %u src %u dst %u op %u, alphatest %u ref %u func %u, wmask %#x, z %u/%u\n", s->rs[27],
                s->rs[19], s->rs[20], s->rs[171], s->rs[15], s->rs[24], s->rs[25], s->rs[168], s->rs[7], s->rs[14]);
        fprintf(stderr, "[dump]   viewport %u %u %u %u\n", s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
        if (s->vs)
            for (int i = 0; i < 16; i++)
                if (shader_of(s->vs)->info.input_mask & (1u << i))
                    fprintf(stderr, "[dump]   vs input v%d usage %u index %u\n", i, shader_of(s->vs)->info.input_usage[i],
                            shader_of(s->vs)->info.input_index[i]);
        fprintf(stderr, "[dump]   zfunc %u, depth bias %g slope %g, cull %u\n", s->rs[23], u2f(s->rs[195]), u2f(s->rs[175]),
                s->rs[22]);
        for (int i = 0; i < 8; i++)
            if (s->texture[i])
                fprintf(stderr, "[dump]   tex%d %ux%u fmt %u usage %#x levels %u mtl %p\n", i, s->texture[i]->width,
                        s->texture[i]->height, s->texture[i]->format, s->texture[i]->usage, s->texture[i]->levels,
                        s->texture[i]->gpu);
        for (int i = 0; i < 8 && env_dump_dir; i++) {  // plain 32-bit textures as PNGs
            struct obj *t = s->texture[i];
            if (!t || t->type != OBJ_TEXTURE || (t->usage & 1) || (t->format != 21 && t->format != 22)) continue;
            id<MTLTexture> mt = texture_of(t);
            id<MTLBuffer> b = [mtl newBufferWithLength:mt.width * mt.height * 4 options:MTLResourceStorageModeShared];
            [mt getBytes:b.contents bytesPerRow:mt.width * 4 fromRegion:MTLRegionMake2D(0, 0, mt.width, mt.height)
             mipmapLevel:0];
            char path[1024];
            snprintf(path, sizeof path, "%s/draw_%lu_tex%d.png", env_dump_dir, draws, i);
            write_png(b, mt.width, mt.height, path);
        }
        if (s->render_target[0])
            fprintf(stderr, "[dump]   last offscreen target %p parent %p\n", last_offscreen_target,
                    last_offscreen_target ? (__bridge void *)target_texture(last_offscreen_target).parentTexture : NULL);
        char err[256];
        char *msl = s->vs ? d3d_shader_msl(shader_of(s->vs)->code, &k.vsv, err, sizeof err) : NULL;
        fprintf(stderr, "%s\n", msl ? strstr(msl, "vertex BLVSOut") : err);
        free(msl);
        msl = s->ps ? d3d_shader_msl(shader_of(s->ps)->code, &k.psv, err, sizeof err) : NULL;
        fprintf(stderr, "%s\n", msl ? strstr(msl, "fragment BLPSOut") : err);
        free(msl);
    }
    // Vertex range read by this draw.
    uint32_t first, nv;
    if (indexed) {
        first = (uint32_t)base_vertex + min_index, nv = nverts;
    } else {
        first = (uint32_t)base_vertex, nv = type == 6 ? count + 2 : index_count(type, count);
    }
    int any_rebased = 0, all_rebased = 1;
    uint32_t in_place = 0;  // streams bound as the static buffer itself (bit n), by stream_data
    struct stream_src src[16];
    id<MTLBuffer> pv[16] = {nil};  // planar test: the bindings, to note
    NSUInteger po[16] = {0};
    BLMotionDraw *m = motion_now;  // the bindings, for drawing it again (BLMotionDraw)
    motion_now = nil;
    for (int b = 0; b < 16; b++) {
        int used = 0;
        for (int i = 0; i < 16; i++)
            if (k.attr[i].format && k.attr[i].buffer == b) used = 1;
        if (!used) continue;
        int rebased;
        id<MTLBuffer> hv = hair_swap ? (hair_swap->vb ? hair_swap->vb : hair_swap->base_vb) : nil;
        if (hv) {
            [e setVertexBuffer:hv offset:0 atIndex:(NSUInteger)b];
            pv[b] = hv, po[b] = 0;
            if (m) m->vb[b] = hv, m->vo[b] = 0;
            continue;
        }
        if (prop_swap && prop_swap->vb[b]) {
            [e setVertexBuffer:prop_swap->vb[b] offset:0 atIndex:(NSUInteger)b];
            pv[b] = prop_swap->vb[b], po[b] = 0;
            if (m) m->vb[b] = prop_swap->vb[b], m->vo[b] = 0;
            continue;
        }
        if (rain_now)
            src[b] = rain_now->src[b], rebased = 1;
        else
            src[b] = stream_data(s->stream[b], s->stream_offset[b], s->stream_stride[b], first, nv, &rebased);
        if (!src[b].buf) {
            LOG_ONCE("[metal] draw without a vertex buffer on stream %d\n", b);
            return;
        }
        any_rebased |= rebased, all_rebased &= rebased;
        if (!rebased) in_place |= 1u << b;
        [e setVertexBuffer:src[b].buf offset:src[b].offset atIndex:(NSUInteger)b];
        pv[b] = src[b].buf, po[b] = src[b].offset;
        if (m) m->vb[b] = src[b].buf, m->vo[b] = src[b].offset;
    }
    if (any_rebased && !all_rebased) {
        // Mixed static and dynamic streams: express everything relative to `first`. Only
        // the streams bound in place move; copies (dynamic or often rewritten buffers)
        // already start at `first`.
        for (int b = 0; b < 16; b++) {
            if (!(in_place & 1u << b)) continue;
            [e setVertexBuffer:src[b].buf offset:src[b].offset + (NSUInteger)first * src[b].stride atIndex:(NSUInteger)b];
            po[b] = src[b].offset + (NSUInteger)first * src[b].stride;
            if (m) m->vo[b] = src[b].offset + (NSUInteger)first * src[b].stride;
        }
    }
    int rel = any_rebased;  // vertex 0 of the bound buffers is vertex `first`
    if (!indexed) {
        if (type == 6) {
            uint32_t ic;
            NSUInteger io;
            MTLIndexType it;
            id<MTLBuffer> ib = index_data(type, NULL, 1, count, &ic, &io, &it);
            [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:ic indexType:it indexBuffer:ib
                   indexBufferOffset:io instanceCount:1 baseVertex:rel ? 0 : (NSInteger)first baseInstance:0];
            planar_note(s, type, count, pv, po, 0, ib, io, it, ic, rel ? 0 : (NSInteger)first, MTLPrimitiveTypeTriangle, 0, 0);
        } else {
            [e drawPrimitives:primitive(type) vertexStart:rel ? 0 : first vertexCount:nv];
            planar_note(s, type, count, pv, po, 0, nil, 0, MTLIndexTypeUInt16, 0, 0, primitive(type), rel ? 0 : first, nv);
        }
        return;
    }
    struct obj *ibo = s->indices;
    if (!ibo) return;
    int is32 = ibo->format == 102;  // D3DFMT_INDEX32
    uint32_t isz = is32 ? 4 : 2, ic;
    // A fan reads count + 2 of the game's indices (index_count is the list it is drawn as).
    uint32_t read = type == 6 && !rain_now ? count + 2 : index_count(type, count);
    if ((uint64_t)start * isz + (uint64_t)read * isz > (rain_now ? rain_now->indices.length : ibo->size)) {
        LOG_ONCE("[metal] index range past the end of the index buffer\n");
        return;
    }
    NSUInteger io;
    MTLIndexType it;
    const uint8_t *idx = rain_now ? rain_now->indices.bytes : (const uint8_t *)bl_g2h(ibo->mem) + (size_t)start * isz;
    id<MTLBuffer> ib = index_data(type, idx, is32, count, &ic, &io, &it);
    NSInteger bv = rel ? -(NSInteger)min_index : base_vertex;
    if (hair_swap) {
        ib = hair_swap->ib, io = 0, it = MTLIndexTypeUInt32, ic = hair_swap->nidx;
        if (hair_swap->vb || hair_swap->base_vb) bv = 0;
    }
    if (prop_swap) ib = prop_swap->ib, io = 0, it = MTLIndexTypeUInt32, ic = prop_swap->nidx, bv = 0;
    if (strands) {
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:hair_swap->npts];
        return;
    }
    if (m && type == 4) {
        m->ib = ib, m->io = io, m->it = it, m->ic = ic, m->bv = bv;
        motion_keep(s, m, start, count, base_vertex);
        lamp_caster_note(m);
    }
    for (int pass = 0; pass < 2; pass++) {
        int hp = pass ? -1 : 0;  // planar test: the hair pass to note it with (-1: not noted)
        if (pass && k.psv.hair && hair_soft_on() && s->rs[15]) {  // hair's blended pass
            hp = 2;
            hair_pass = 2, draw_tess = k.vsv.tess;
            ok = setup_draw(s, e, type, el, nel, &k);
            hair_pass = 0, draw_tess = 0;
            if (!ok) break;
        } else if (pass) {  // a see-through map surface's depth (overlay_depth)
            // Not decals (posters, stains: a depth bias pulls them off their wall): the wall's
            // depth is there already, and where two overlap the later one's dithered depth
            // test against the earlier's flickered.
            const uint32_t *rs = s->rs;
            if (view_state != 1 || !k.psv.lightmap || !rs[27] || !rs[7] || rs[14] || !s->depth_stencil ||
                rs[195] || rs[175] || k.blend[1] != 5 || k.blend[2] != 6)  // SRCALPHA, INVSRCALPHA
                break;
            overlay_depth = 1, draw_tess = k.vsv.tess;
            ok = setup_draw(s, e, type, el, nel, &k);
            overlay_depth = 0, draw_tess = 0;
            if (!ok) break;
        }
        if (k.vsv.tess && draw_pre)
            draw_patches(e, ib, io, it, ic, bv);
        else
            [e drawIndexedPrimitives:primitive(type) indexCount:ic indexType:it indexBuffer:ib indexBufferOffset:io
                       instanceCount:1 baseVertex:bv baseInstance:0];
        if (hp >= 0) {  // planar test
            int was = hair_pass;
            hair_pass = hp;
            planar_note(s, type, count, pv, po, 1, ib, io, it, ic, bv, primitive(type), 0, 0);
            hair_pass = was;
        }
    }
}

void d3d_render_draw_up(struct d3d_state *s, uint32_t type, uint32_t min_index, uint32_t nverts, uint32_t count,
                        uint32_t indices, uint32_t index_format, uint32_t data, uint32_t stride)
{
    ensure_device();
    draws++, frame_draws++;
    log_draw(s, indices ? "drawindexedup" : "drawup", type, count);
    if (!s->render_target[0] || !count || !stride) return;
    if (rain_sheet(s)) LOG_ONCE("[metal] rain: the rain sheet drawn from memory (DrawPrimitiveUP), not held\n");
    struct element el[64];
    int nel = vertex_elements(s, el, 64);
    post_before_draw(s, el, nel);
    hair_before_draw(s);
    flush_sampled_clears(s);
    BLRender *e = pass(s);
    struct pipe_key k;
    // UP draws read stream 0 with the given stride.
    uint32_t saved_stride = s->stream_stride[0];
    s->stream_stride[0] = stride;
    draw_prims = count;
    int ok = setup_draw(s, e, type, el, nel, &k);
    s->stream_stride[0] = saved_stride;
    if (!ok) return;
    uint32_t nv = indices ? min_index + nverts : (type == 6 ? count + 2 : index_count(type, count));
    NSUInteger vo;
    id<MTLBuffer> vb = upload(bl_g2h(data), (NSUInteger)nv * stride, &vo);
    [e setVertexBuffer:vb offset:vo atIndex:0];
    if (!indices && type != 6) {
        [e drawPrimitives:primitive(type) vertexStart:0 vertexCount:nv];
        return;
    }
    uint32_t ic;
    NSUInteger io;
    MTLIndexType it;
    id<MTLBuffer> ib = index_data(type, indices ? bl_g2h(indices) : NULL, index_format == 102, count, &ic, &io, &it);
    [e drawIndexedPrimitives:primitive(type) indexCount:ic indexType:it indexBuffer:ib indexBufferOffset:io
               instanceCount:1 baseVertex:0 baseInstance:0];
}

// --- copies, read back and frame dumps -------------------------------------------------

// A BGRA8 copy of a colour target in another format (the deep-colour back buffer).
static id<MTLTexture> as_bgra8(id<MTLTexture> t)
{
    if (t.pixelFormat == MTLPixelFormatBGRA8Unorm) return t;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:t.width height:t.height
                                                                             mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> copy = [mtl newTextureWithDescriptor:td];
    uint32_t r[4] = {0, 0, (uint32_t)t.width, (uint32_t)t.height};
    stretch_draw(t, r, copy, r, 0);
    return copy;
}

// Copies a colour target into a shared BGRA8 buffer and waits; returns its contents.
static id<MTLBuffer> read_target(id<MTLTexture> t)
{
    end_pass();
    t = as_bgra8(t);
    NSUInteger row = t.width * 4;
    id<MTLBuffer> b = [mtl newBufferWithLength:row * t.height options:MTLResourceStorageModeShared];
    BLCompute *blit = stat_compute(__func__);
    [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0
      destinationBytesPerRow:row destinationBytesPerImage:row * t.height];
    [blit endEncoding];
    static id<MTLSharedEvent> done;
    static uint64_t n;
    if (!done) done = [mtl newSharedEvent];
    commit(nil);
    [queue signalEvent:done value:++n];
    [done waitUntilSignaledValue:n timeoutMS:UINT64_MAX];
    return b;
}

static void write_png(id<MTLBuffer> b, NSUInteger w, NSUInteger h, const char *path)
{
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, b.contents, w * h * 4, NULL);
    CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs,
                                   kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst, dp, NULL,
                                   false, kCGRenderingIntentDefault);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CFRelease(url);
    CGImageRelease(img);
    CGDataProviderRelease(dp);
    CGColorSpaceRelease(cs);
    fprintf(stderr, "[metal] wrote %s\n", dst ? path : "(failed)");
}

// BL_DARK_LOG=1: each frame's picture shrunk to 64 x 36 and read back; one at under a third
// of the last one's brightness is logged, and the first ten written whole.
static void dark_check(id<MTLTexture> back, unsigned long n)
{
    static int on = -1, written;
    static float last;
    static id<MTLTexture> small;
    if (on < 0) on = getenv("BL_DARK_LOG") != NULL;
    if (!on) return;
    if (!small) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:64
                                                                                     height:36
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        small = [mtl newTextureWithDescriptor:td];
    }
    uint32_t a[4] = {0, 0, (uint32_t)back.width, (uint32_t)back.height}, b[4] = {0, 0, 64, 36};
    stretch_draw(back, a, small, b, 1);
    const uint8_t *px = [read_target(small) contents];
    float sum = 0;
    for (int i = 0; i < 64 * 36; i++) sum += 0.0722f * px[4 * i] + 0.7152f * px[4 * i + 1] + 0.2126f * px[4 * i + 2];
    float mean = sum / (64 * 36);
    if (last > 3 && mean < last / 3) {
        fprintf(stderr, "[metal] dark frame %lu: brightness %.1f (the last %.1f)\n", n, mean, last);
        if (written < 10) {
            const char *dir = getenv("BL_DUMP_DIR") ? getenv("BL_DUMP_DIR") : ".";
            char path[1024];
            snprintf(path, sizeof path, "%s/dark_%lu.png", dir, n);
            write_png(read_target(back), back.width, back.height, path), written++;
        }
    }
    last = mean;
}

static int dump_this_frame(unsigned long n)
{
    const char *list = getenv("BL_DUMP_FRAME");
    if (!list) return 0;
    for (const char *p = list; *p;) {
        char *end;
        unsigned long v = strtoul(p, &end, 10);
        if (end == p) break;
        if (v == n) return 1;
        p = *end ? end + 1 : end;
    }
    return 0;
}

void d3d_render_read_back(struct obj *rt)
{
    // GetRenderTargetData: the guest copy of a render target after GPU rendering. The
    // game's copy is 32-bit (A8R8G8B8, X8R8G8B8); ours may be deeper (the back buffer in
    // 16-bit float with BL_DEEP_COLOR), which read_target converts. Not the shadow atlas.
    id<MTLTexture> t = (__bridge id<MTLTexture>)rt->gpu;
    if (!t || !rt->mem || (rt->format != 21 && rt->format != 22) || rt == shadow_atlas || obj_scale(rt) > 1 ||
        rt->pitch < rt->width * 4)
        return;
    flush_clear_of(rt);
    end_pass();
    if (t.width != rt->width || t.height != rt->height) {  // drawn at a resolution changed live
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat
                                                                                      width:rt->width
                                                                                     height:rt->height
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> c = [mtl newTextureWithDescriptor:td];
        uint32_t a[4] = {0, 0, (uint32_t)t.width, (uint32_t)t.height}, b[4] = {0, 0, rt->width, rt->height};
        stretch_draw(t, a, c, b, 1);
        t = c;
    }
    id<MTLBuffer> b = read_target(t);
    for (uint32_t y = 0; y < rt->height; y++)
        memcpy((uint8_t *)bl_g2h(rt->mem) + y * rt->pitch, (uint8_t *)b.contents + y * rt->width * 4, rt->width * 4);
}

// --- the present thread ----------------------------------------------------------------
// The game's thread never waits for the screen. present draws the frame's pictures (with
// frame generation the in-between one first, then the game's) into one of three slots in
// the layer's format (shown_start), and next_frame hands the slot over once the frame is
// committed. This thread waits for the GPU to finish it, then copies each picture into its
// own drawable on its own queue and shows it: the in-between one at once, the game's half
// the time between the game's frames later, so the two are evenly spaced however fast the
// game runs. Each picture stays up at least its hold when the screen's refresh is a whole
// multiple of the cap (paced_present).
#define SHOWN_SLOTS 3
struct shown_job { int slot, n, paced; uint64_t value; double interval, hold; };
static id<MTLTexture> shown_tex[SHOWN_SLOTS][2];
static id<MTL4CommandAllocator> shown_alloc[SHOWN_SLOTS][2];
static _Atomic int shown_busy[SHOWN_SLOTS];  // the slot's job and its copies not yet done
static dispatch_semaphore_t shown_free;       // slots neither being shown nor waiting to be
static id<MTLSharedEvent> shown_event;        // each handed-over frame's value, once done on the GPU
static uint64_t shown_value;
static id<MTL4CommandQueue> shown_queue;
static id<MTL4CommandBuffer> shown_cmd;
static id<MTLResidencySet> shown_set;
static struct shown_job shown_jobs[SHOWN_SLOTS], shown_pending;  // shown_pending.n: pictures drawn this frame
static unsigned shown_head, shown_tail;
static pthread_mutex_t shown_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t shown_cond = PTHREAD_COND_INITIALIZER;
static uint64_t shown_wait_ns;  // the game's thread waiting for a free slot (BL_PACING_STATS)
static _Atomic unsigned shown_count;  // pictures shown (BL_PACING_STATS)
static int paced_present(void);
static void count_presented(id<CAMetalDrawable> drawable);

static void shown_release(int slot)
{
    if (--shown_busy[slot] == 0) dispatch_semaphore_signal(shown_free);
}

static uint64_t shown_ticks(double seconds)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (uint64_t)(seconds * 1e9 * tb.denom / tb.numer);
}

static void *shown_thread(void *arg)
{
    (void)arg;
    pthread_setname_np("bl present");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        pthread_mutex_lock(&shown_lock);
        while (shown_head == shown_tail) pthread_cond_wait(&shown_cond, &shown_lock);
        struct shown_job j = shown_jobs[shown_head % SHOWN_SLOTS];
        pthread_mutex_unlock(&shown_lock);
        if (![shown_event waitUntilSignaledValue:j.value timeoutMS:5000])
            fprintf(stderr, "[metal] present: frame %llu not done on the GPU after 5 s; shown as it is\n",
                    (unsigned long long)j.value);
        uint64_t first = 0;
        for (int i = 0; i < j.n; i++) {
            if (i) mach_wait_until(first + shown_ticks(j.interval / 2));
            @autoreleasepool {
                id<MTLTexture> t = shown_tex[j.slot][i];
                id<CAMetalDrawable> d = [layer nextDrawable];
                if (!i) first = mach_absolute_time();
                if (!d || d.texture.width != t.width || d.texture.height != t.height ||
                    d.texture.pixelFormat != t.pixelFormat) {
                    static _Atomic unsigned skipped;
                    unsigned k = ++skipped;
                    if (!(k & (k - 1)))  // the 1st, 2nd, 4th, 8th...
                        fprintf(stderr, "[metal] present: picture skipped (%s), %u so far\n",
                                d ? "the window's size or format changed" : "no drawable", k);
                    continue;
                }
                id<MTL4CommandAllocator> a = shown_alloc[j.slot][i];
                [a reset];
                [shown_cmd beginCommandBufferWithAllocator:a];
                id<MTL4ComputeCommandEncoder> e = [shown_cmd computeCommandEncoder];
                [e copyFromTexture:t toTexture:d.texture];
                [e endEncoding];
                [shown_cmd endCommandBuffer];
                int slot = j.slot;
                shown_busy[slot]++;
                MTL4CommitOptions *o = [MTL4CommitOptions new];
                [o addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
                  if (f.error)
                      fprintf(stderr, "[metal] present: copy failed on the GPU: %s\n", f.error.localizedDescription.UTF8String);
                  shown_release(slot);
                }];
                [shown_queue waitForDrawable:d];
                id<MTL4CommandBuffer> list[1] = {shown_cmd};
                [shown_queue commit:list count:1 options:o];
                [shown_queue signalDrawable:d];
                if (env_pacing_stats) count_presented(d);
                if (j.paced) [d presentAfterMinimumDuration:j.hold];
                else [d present];
                shown_count++;
            }
        }
        pthread_mutex_lock(&shown_lock);
        shown_head++;
        pthread_mutex_unlock(&shown_lock);
        shown_release(j.slot);
    }
    return NULL;
}

// Once the window is open: the thread, its queue (with the layer's drawables resident).
static void shown_setup(void)
{
    shown_queue = [mtl newMTL4CommandQueue];
    shown_cmd = [mtl newCommandBuffer];
    MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
    rd.initialCapacity = 2 * SHOWN_SLOTS;
    shown_set = [mtl newResidencySetWithDescriptor:rd error:nil];
    [shown_queue addResidencySet:shown_set];
    [shown_queue addResidencySet:layer.residencySet];
    shown_event = [mtl newSharedEvent];
    shown_free = dispatch_semaphore_create(SHOWN_SLOTS);
    for (int s = 0; s < SHOWN_SLOTS; s++)
        for (int i = 0; i < 2; i++) shown_alloc[s][i] = [mtl newCommandAllocator];
    pthread_t t;
    pthread_create(&t, NULL, shown_thread, NULL);
    pthread_detach(t);
}

// From present: the next slot, once free, its pictures made again (every slot drained
// first) when the size or the layer's format (HDR) changed. NULL without a window.
static id<MTLTexture> __strong *shown_start(NSUInteger w, NSUInteger h)
{
    if (!layer) return NULL;
    if (!shown_queue) shown_setup();
    id<MTLTexture> t = shown_tex[0][0];
    if (!t || t.width != w || t.height != h || layer_hdr != env_hdr) {
        for (int s = 0; s < SHOWN_SLOTS; s++) dispatch_semaphore_wait(shown_free, DISPATCH_TIME_FOREVER);
        layer_format();
        [shown_set removeAllAllocations];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:layer.pixelFormat
                                                                                     width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        for (int s = 0; s < SHOWN_SLOTS; s++)
            for (int i = 0; i < 2; i++) {
                shown_tex[s][i] = [mtl newTextureWithDescriptor:td];
                shown_tex[s][i].label = @"Shown";
                [shown_set addAllocation:shown_tex[s][i]];
            }
        [shown_set commit];
        for (int s = 0; s < SHOWN_SLOTS; s++) dispatch_semaphore_signal(shown_free);
    }
    uint64_t t0 = hitch_now();
    dispatch_semaphore_wait(shown_free, DISPATCH_TIME_FOREVER);
    shown_wait_ns += hitch_now() - t0;
    // A slot that is free: they can come free out of turn (each when its last copy's
    // feedback arrives), so not simply the next one round.
    int slot = 0;
    while (slot < SHOWN_SLOTS - 1 && shown_busy[slot]) slot++;
    shown_pending.slot = slot;
    shown_busy[slot] = 1;
    return shown_tex[slot];
}

// From next_frame, after the commit: the slot to the present thread, with the time
// between the game's frames (smoothed) to space its pictures by.
static void shown_hand_over(void)
{
    static uint64_t last;
    static double interval;
    uint64_t now = hitch_now();
    double dt = last ? (now - last) / 1e9 : 0, least = fps_max > 0 ? 1 / fps_max : 1 / 240.0;
    last = now;
    if (dt > 0) interval = interval > 0 ? interval + (dt - interval) * 0.1 : dt;
    struct shown_job j = shown_pending;
    shown_pending.n = 0;
    j.interval = fmin(fmax(interval, least), 0.1);
    j.paced = paced_present();
    j.hold = j.n > 1 ? least / 2 : least;
    j.value = ++shown_value;
    [queue signalEvent:shown_event value:j.value];
    pthread_mutex_lock(&shown_lock);
    shown_jobs[shown_tail++ % SHOWN_SLOTS] = j;
    pthread_cond_signal(&shown_cond);
    pthread_mutex_unlock(&shown_lock);
}

static void next_frame(void)
{
    __block dispatch_semaphore_t sem = in_flight;
    static int gpu_stats = -1;
    if (gpu_stats < 0) gpu_stats = getenv("BL_GPU_STATS") != NULL;
    int stats = gpu_stats;
    unsigned long frame = frames;
    int slot = frame_slot, pstats = gpu_pass_stats > 0;
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> b) {
      // Failed frames, counted: one a run hid that every frame after it failed too.
      static int failed;
      if (b.error && failed++ == 0)
          fprintf(stderr, "[metal] frame %lu failed on the GPU: %s\n", frame, b.error.localizedDescription.UTF8String);
      if (frame % 100 == 0 && failed) fprintf(stderr, "[metal] %d frames failed on the GPU (to frame %lu)\n", failed, frame), failed = 0;
      if (pstats) pass_stats_done(slot, frame);
      if (stats) {  // BL_GPU_STATS=1: mean GPU time per frame, every 100 frames
          static double sum;
          static int n;
          sum += b.GPUEndTime - b.GPUStartTime;
          if (++n == 100) fprintf(stderr, "[gpu] %.2f ms a frame (to frame %lu)\n", sum * 10, frame), sum = 0, n = 0;
      }
      dispatch_semaphore_signal(sem);
    }];
    commit(options);
    ue_hud_committed();
    if (shown_pending.n) shown_hand_over();  // the pictures present drew, to the present thread
    uint64_t t0 = hitch_now();
    dispatch_semaphore_wait(in_flight, DISPATCH_TIME_FOREVER);
    hitch_wait_ns += hitch_now() - t0;
    frame_slot = (frame_slot + 1) % FRAMES_IN_FLIGHT;
    [allocators[frame_slot] reset];
    mtl4_end_frame(frames);
    chunk_index = chunk_used = 0, chunk_buf = nil;
    pass_count[frame_slot] = 0;
}

// Frame pacing. The game is capped at fps_max (its physics and scripts expect 60), but
// a plain present shows each frame at the next refresh after the GPU finishes, so on a
// 120 Hz ProMotion screen the small jitter of the cap's sleep makes frames alternate
// between one and three refreshes. When the refresh rate is a whole multiple of the cap,
// each frame is instead held for at least 1/fps_max (two refreshes at 120 Hz), which
// gives an even cadence. Other rates (144 Hz, say) keep the plain present: holding a
// frame for whole refreshes there would slow the game below the cap.
static int paced_present(void)
{
    static int checked_at = -1000, paced = -1;
    if (env_pacing && fps_max > 0 && (long)frames - checked_at >= 120) {  // the window may change screens
        checked_at = (int)frames;
        int hz = bl_cocoa_refresh_rate();
        double ratio = hz / fps_max;
        int whole = (int)(ratio + 0.5);
        int now = whole >= 1 && fabs(ratio - whole) < 0.01;
        if (now != paced)
            fprintf(stderr, "[present] screen %d Hz, cap %g: %s\n", hz, fps_max,
                    now ? "holding each frame for whole refreshes" : "plain present");
        paced = now;
    }
    return paced > 0;
}

// BL_PACING_STATS=1 logs how many refreshes apart frames actually reached the screen.
static void count_presented(id<CAMetalDrawable> drawable)
{
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static double last;
    static unsigned hist[5], total;
    double hz = bl_cocoa_refresh_rate();
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
      double t = d.presentedTime;
      if (t <= 0 || hz <= 0) return;  // dropped
      os_unfair_lock_lock(&lock);
      if (last > 0) {
          int n = (int)((t - last) * hz + 0.5);
          hist[n < 1 ? 0 : n > 4 ? 4 : n]++;
          if (++total == 600) {
              fprintf(stderr, "[pacing] last 600 frames, refreshes apart: 1:%u 2:%u 3:%u 4+:%u (dropped/odd %u)\n",
                      hist[1], hist[2], hist[3], hist[4], hist[0]);
              memset(hist, 0, sizeof hist), total = 0;
          }
      }
      last = t;
      os_unfair_lock_unlock(&lock);
    }];
}

// HDR output (BL_HDR): hdr_present from `pic` into `out`.
static void hdr_draw(id<MTLTexture> pic, id<MTLTexture> out, int preview)
{
    float headroom = hdr_headroom();
    LOG_ONCE("[metal] HDR: headroom %g, peak %g\n", headroom, fminf(headroom, env_hdr_peak));
    float hp[4] = {headroom, (float)preview};
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    BLRender *e = stat_render(rp, __func__);
    [e setRenderPipelineState:ssr_pipeline(3, out.pixelFormat, MTLPixelFormatInvalid)];
    [e setFragmentTexture:pic atIndex:0];
    [e setFragmentBytes:hp length:sizeof hp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// Into a slot picture (shown_start), in the layer's format: HDR's is tone mapped, a blit
// needs equal formats, a draw converts (10-bit with deep colour).
static void copy_to_shown(id<MTLTexture> t, id<MTLTexture> out)
{
    end_pass();
    if (out.pixelFormat == MTLPixelFormatRGBA16Float) {
        hdr_draw(t, out, 0);
    } else if (t.pixelFormat == out.pixelFormat) {
        BLCompute *blit = stat_compute(__func__);
        [blit copyFromTexture:t toTexture:out];
        [blit endEncoding];
    } else {
        uint32_t r[4] = {0, 0, (uint32_t)t.width, (uint32_t)t.height};
        stretch_draw(t, r, out, r, 0);
    }
    end_pass();
}

// From present: the picture between the last frame and this one (fg_out), when frame
// generation has what it needs (the frame generation section); `back` this frame's.
// BL_PACING_STATS=1 also counts why frames had no picture between (logged from present).
static unsigned fg_why[5];  // shown, no world this frame or the last, history reset, size, screen

static int fg_between(id<MTLTexture> back)
{
    if (fg_noted + 1 != (long)frames || fg_noted_before + 1 != fg_noted || !fg) return fg_why[1]++, 0;
    if (fg_noted_reset) return fg_why[2]++, 0;
    if (fg_out.width != back.width || fg_out.height != back.height) return fg_why[3]++, 0;
    if (layer) {  // a screen showing twice the cap's frames, or whole multiples of that
        static long checked_at = -1000;
        static int fits = -1;
        if ((long)frames - checked_at >= 120) {
            checked_at = (long)frames;
            int hz = bl_cocoa_refresh_rate();
            double ratio = hz / (2 * fps_max);
            int whole = (int)(ratio + 0.5), now = whole >= 1 && fabs(ratio - whole) < 0.01;
            if (now != fits)
                fprintf(stderr, "[present] frame generation: screen %d Hz, cap %g: %s\n", hz, fps_max,
                        now ? "a picture between each two" : "off (it needs a screen at twice the cap)");
            fits = now;
        }
        if (!fits) return fg_why[4]++, 0;
    }
    fg_why[0]++;
    uint32_t r[4] = {0, 0, (uint32_t)back.width, (uint32_t)back.height};
    stretch_draw(back, r, fg_frame, r, 0);
    end_pass();
    mtl4_track(fg_world[0]), mtl4_track(fg_world[1]), mtl4_track(fg_frame), mtl4_track(fg_out);
    mtl4_track(taa_z), mtl4_track(taa_mv);
    fg.colorTexture = fg_world[fg_at];
    fg.prevColorTexture = fg_world[fg_at ^ 1];
    fg.depthTexture = taa_z;
    fg.motionTexture = taa_mv;
    fg.uiTexture = fg_frame;
    fg.uiTextureComposited = YES;
    fg.outputTexture = fg_out;
    fg.motionVectorScaleX = (float)taa_mv.width, fg.motionVectorScaleY = (float)taa_mv.height;
    fg.jitterOffsetX = fg_jitter[0], fg.jitterOffsetY = fg_jitter[1];
    fg.depthReversed = NO;
    // The world view's projection: depth alpha + beta / w, so near where it is 0 and far
    // where it is 1 (very far, or none); p11 the cotangent of half the vertical view.
    float alpha = fg_proj[0], beta = fg_proj[1];
    fg.nearPlane = alpha != 0 ? fmaxf(-beta / alpha, 0.01f) : 1;
    fg.farPlane = 1 - alpha < 0 ? fminf(beta / (1 - alpha), 1e6f) : 1e6f;
    fg.fieldOfView = fg_proj[3] > 0 ? 2 * atanf(1 / fg_proj[3]) * 180 / (float)M_PI : 75;
    fg.aspectRatio = fg_proj[2] > 0 ? fg_proj[3] / fg_proj[2] : (float)back.width / back.height;
    fg.deltaTime = (float)(1 / fps_max);
    fg.shouldResetHistory = NO;
    [fg encodeToCommandBuffer:command_buffer()];
    LOG_ONCE("[metal] frame generation: first picture between two frames (frame %lu)\n", frames);
    return 1;
}

// The quest compass (bl_compass.c) across the top of the screen, in play only: a world
// drawn this frame and the game's pointer hidden (no dialogue, inventory or
// menu open). Drawn on the back buffer over the HUD, as the HUD is.
int bl_window_cursor_hidden(void);
int bl_compass_draw(uint32_t w, uint32_t h, const float rows[3][4], void *bgra);
static void compass_overlay(id<MTLTexture> t)
{
    if (!env_compass || !last_3d || !bl_window_cursor_hidden()) return;
    uint32_t w = (uint32_t)(t.width * 0.34), h = (uint32_t)(w * 0.1);
    if (w < 64 || h < 8) return;
    static void *px;
    static uint32_t pw, ph;
    if (pw != w || ph != h) free(px), px = malloc((size_t)w * h * 4), pw = w, ph = h;
    int drawn = px ? bl_compass_draw(w, h, (const float(*)[4])view_rows, px) : 0;
    if (!drawn) return;
    // 2: the picture is the one shown last frame, already in `shown`. The ring is turned
    // per new picture, not per frame, so it has one more: a texture is written again only
    // after FRAMES_IN_FLIGHT newer ones, each shown for a frame at least.
    static id<MTLTexture> ring[FRAMES_IN_FLIGHT + 1], shown;
    static int next;
    id<MTLTexture> img = shown;
    if (drawn != 2 || !img) {
        img = ring[next];
        if (!img || img.width != w || img.height != h) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            img = ring[next] = [mtl newTextureWithDescriptor:td];
        }
        [img replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
        shown = img, next = (next + 1) % (FRAMES_IN_FLIGHT + 1);
    }
    end_pass();
    uint32_t x0 = (uint32_t)(t.width - w) / 2, y0 = (uint32_t)(t.height * 0.02);
    uint32_t sr[4] = {0, 0, w, h}, dr[4] = {x0, y0, x0 + w, y0 + h};
    stretch_draw_ex(img, sr, t, dr, 0, 1);
}

// The gothic menus (runtime/bl_menu.c, the pause menu; runtime/bl_options.c, the options
// dialog) have the game behind them, darkened and reddened, as in the mockups: the last
// world view (hdr_world, without the view model and HUD), softened through a quarter-size
// copy, under an overlay with the mockup's layers: a dark red gradient, a faint red glow
// behind the menu, a vignette, and a red glow behind each highlighted label. The menu asks
// for it when it paints (bl_metal_backdrop), so it goes over the HUD and anything else
// drawn before. Without a level there is no
// world to show and the overlay darkens what is behind. The overlay is drawn in software at
// a quarter of the size, again only when the screen, the style or the glows change.
#define PAUSE_GLOWS 4
static struct d3d_state *pause_state;  // the device's state, from the last present
static int pause_style, pause_world, pause_nglow, pause_glow[PAUSE_GLOWS][4];
static int pause_sw, pause_sh;  // the screen the glows are measured on (the game's, not the back buffer's)
static void pause_backdrop(id<MTLTexture> t);

// The world view is copied only while a menu over it may need the copy: from the key that
// opens the menu (bl_cocoa.m) and for as long as the menu paints, KEEP_WORLD frames on.
// Returns 0 while a world is being drawn whose copy is still to come.
#define KEEP_WORLD 120
int bl_metal_keep_world(void)
{
    world_keep = frames + KEEP_WORLD;
    int drawing = world_drawn_frame && world_drawn_frame + 2 >= frames;
    return !drawing || (hdr_world && hdr_world_frame == world_drawn_frame);
}

void bl_metal_backdrop(int style, int world, const int (*glows)[4], int n, int sw, int sh)
{
    if (world) bl_metal_keep_world();
    pause_style = style, pause_world = world, pause_nglow = n <= PAUSE_GLOWS && sw > 0 && sh > 0 ? n : 0;
    pause_sw = sw, pause_sh = sh;
    memset(pause_glow, 0, sizeof pause_glow);
    if (pause_nglow > 0) memcpy(pause_glow, glows, sizeof pause_glow[0] * pause_nglow);
    struct d3d_state *s = pause_state;
    if (!s || !s->back_buffer || s->render_target[0] != s->back_buffer) return;
    world_end_now(s);
    flush_clears(s);
    pause_backdrop(target_texture(s->back_buffer));
}

#define HUD_IMAGES 2
void bl_metal_hud_image(int slot, const void *bgra, uint32_t w, uint32_t h, int x, int y, int sw, int sh,
                        unsigned long version)
{
    struct d3d_state *s = pause_state;
    if (slot < 0 || slot >= HUD_IMAGES || !w || !h || sw <= 0 || sh <= 0) return;
    if (!s || !s->back_buffer || s->render_target[0] != s->back_buffer) return;
    world_end_now(s);
    id<MTLTexture> t = target_texture(s->back_buffer);
    double kx = (double)t.width / sw, ky = (double)t.height / sh;
    long x0 = lround(x * kx), y0 = lround(y * ky), x1 = lround((x + (double)w) * kx), y1 = lround((y + (double)h) * ky);
    if (x0 < 0 || y0 < 0 || x1 > (long)t.width || y1 > (long)t.height || x1 <= x0 || y1 <= y0) return;
    static id<MTLTexture> ring[HUD_IMAGES][FRAMES_IN_FLIGHT];
    static unsigned long uploaded[HUD_IMAGES][FRAMES_IN_FLIGHT];
    id<MTLTexture> img = ring[slot][frame_slot];
    if (!img || img.width != w || img.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        img = ring[slot][frame_slot] = [mtl newTextureWithDescriptor:td];
        uploaded[slot][frame_slot] = 0;
    }
    if (uploaded[slot][frame_slot] != version) {
        [img replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bgra bytesPerRow:w * 4];
        uploaded[slot][frame_slot] = version;
    }
    flush_clears(s);
    end_pass();
    uint32_t sr[4] = {0, 0, w, h}, dr[4] = {(uint32_t)x0, (uint32_t)y0, (uint32_t)x1, (uint32_t)y1};
    stretch_draw_ex(img, sr, t, dr, 1, 1);
}

static void over(float *p, float r, float g, float b, float a)
{
    if (a <= 0) return;
    a = fminf(a, 1);
    p[0] = r / 255 * a + p[0] * (1 - a), p[1] = g / 255 * a + p[1] * (1 - a), p[2] = b / 255 * a + p[2] * (1 - a);
    p[3] = a + p[3] * (1 - a);
}

static void pause_overlay(uint8_t *px, uint32_t w, uint32_t h, uint32_t fw, uint32_t fh)
{
    float u = fh / 1080.0f;  // the mockup's pixels
    // Per style, the left-to-right gradient's stops (place, colour, alpha), and the red
    // glow: its box, its centre, its radii (to the box's farthest corner) and its alpha.
    static const float stops_for[2][4][5] = {
        {{0, 10, 4, 5, .95f}, {.30f, 14, 3, 5, .88f}, {.62f, 46, 5, 10, .66f}, {1, 22, 3, 6, .72f}},
        {{0, 10, 4, 5, .94f}, {.45f, 14, 3, 5, .86f}, {.80f, 40, 5, 9, .70f}, {1, 22, 3, 6, .74f}}};
    static const float glow_for[2][9] = {{-200, 260, 900, 960, 240, 610, 933, 495, .3f},
                                         {0, 200, 1400, 960, 490, 580, 1287, 537, .26f}};
    const float(*stops)[5] = stops_for[pause_style != 0], *gl = glow_for[pause_style != 0];
    int tint = pause_style != 2;  // 2: only the glows (the start-up menu, over its smoke)
    for (uint32_t j = 0; j < h; j++) {
        float y = (j + .5f) * fh / h;
        for (uint32_t i = 0; i < w; i++) {
            float x = (i + .5f) * fw / w, p[4] = {0, 0, 0, 0}, t = x / fw;
            int k = t < stops[1][0] ? 0 : t < stops[2][0] ? 1 : 2;
            if (tint) {
            float f = (t - stops[k][0]) / (stops[k + 1][0] - stops[k][0]);
            over(p, stops[k][1] + (stops[k + 1][1] - stops[k][1]) * f, stops[k][2] + (stops[k + 1][2] - stops[k][2]) * f,
                 stops[k][3] + (stops[k + 1][3] - stops[k][3]) * f, stops[k][4] + (stops[k + 1][4] - stops[k][4]) * f);
            if (x > gl[0] * u && x < gl[2] * u && y > gl[1] * u && y < gl[3] * u) {
                float dx = (x - gl[4] * u) / (gl[6] * u), dy = (y - gl[5] * u) / (gl[7] * u);
                over(p, 140, 14, 26, gl[8] * (1 - sqrtf(dx * dx + dy * dy) / .65f));
            }
            float vx = (x - fw / 2.0f) / (fw * .7071f), vy = (y - fh / 2.0f) / (fh * .7071f), d = sqrtf(vx * vx + vy * vy);
            over(p, 5, 2, 3, d < .35f ? 0 : d < .7f ? .55f * (d - .35f) / .35f : .55f + .37f * fminf((d - .7f) / .3f, 1));
            }
            for (int k = 0; k < pause_nglow; k++) {
                const int *g0 = pause_glow[k];
                if (g0[2] <= g0[0]) continue;
                // The glow's box from the game's screen to the back buffer, which since the
                // menus went to the window's own detail can be larger.
                float kx = (float)fw / pause_sw, ky = (float)fh / pause_sh;
                float glow[4] = {g0[0] * kx, g0[1] * ky, g0[2] * kx, g0[3] * ky};
                float gx = (x - (glow[0] + glow[2]) / 2.0f) / ((glow[2] - glow[0]) / 2.0f + 22 * u);
                float gy = (y - (glow[1] + glow[3]) / 2.0f) / ((glow[3] - glow[1]) / 2.0f + 22 * u);
                float g = 1 - sqrtf(gx * gx + gy * gy);
                if (g > 0) over(p, 224, 40, 58, .35f * g * g);
            }
            uint8_t *o = px + ((size_t)j * w + i) * 4;  // BGRA, premultiplied
            o[0] = (uint8_t)lroundf(p[2] * 255), o[1] = (uint8_t)lroundf(p[1] * 255);
            o[2] = (uint8_t)lroundf(p[0] * 255), o[3] = (uint8_t)lroundf(p[3] * 255);
        }
    }
}

static void pause_backdrop(id<MTLTexture> t)
{
    uint32_t fw = (uint32_t)t.width, fh = (uint32_t)t.height, full[4] = {0, 0, fw, fh};
    // Opened some other way than by its key (a console command): the last world view was not
    // copied, and the picture as it stands serves.
    if (pause_world && (!hdr_world || hdr_world_frame != world_drawn_frame)) {
        end_pass();
        hdr_world = ao_texture(7, t.pixelFormat, fw, fh);
        hdr_world_frame = world_drawn_frame;
        BLCompute *blit = stat_compute(__func__);
        [blit copyFromTexture:t toTexture:hdr_world];
        [blit endEncoding];
    }
    if (hdr_world && pause_world) {
        uint32_t ws[4] = {0, 0, (uint32_t)hdr_world.width, (uint32_t)hdr_world.height};
        uint32_t hr[4] = {0, 0, fw / 2, fh / 2}, qr[4] = {0, 0, fw / 4, fh / 4};
        id<MTLTexture> half = ao_texture(19, t.pixelFormat, fw / 2, fh / 2), quarter = ao_texture(20, t.pixelFormat, fw / 4, fh / 4);
        stretch_draw(hdr_world, ws, half, hr, 1);
        stretch_draw(half, hr, quarter, qr, 1);
        stretch_draw(quarter, qr, t, full, 1);
    }
    uint32_t w = fw / 4, h = fh / 4;
    if (!w || !h) return;
    static uint8_t *px;
    static uint32_t pw, ph;
    static int made[4 + PAUSE_GLOWS * 4] = {-1}, want[4 + PAUSE_GLOWS * 4];
    static unsigned long version, uploaded[FRAMES_IN_FLIGHT];
    want[0] = pause_style, want[1] = pause_nglow, want[2] = pause_sw, want[3] = pause_sh;
    memcpy(want + 4, pause_glow, sizeof pause_glow);
    if (pw != w || ph != h || memcmp(made, want, sizeof made)) {
        if (pw != w || ph != h) free(px), px = malloc((size_t)w * h * 4), pw = w, ph = h;
        if (!px) return;
        pause_overlay(px, w, h, fw, fh);
        memcpy(made, want, sizeof made);
        version++;
    }
    static id<MTLTexture> ring[FRAMES_IN_FLIGHT];
    id<MTLTexture> img = ring[frame_slot];
    if (!img || img.width != w || img.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        img = ring[frame_slot] = [mtl newTextureWithDescriptor:td];
        uploaded[frame_slot] = 0;
    }
    if (uploaded[frame_slot] != version) {
        [img replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
        uploaded[frame_slot] = version;
    }
    uint32_t sr[4] = {0, 0, w, h};
    stretch_draw_ex(img, sr, t, full, 1, 1);
}

// Metal hands out some objects (each pass's encoder among them) that are freed only when an
// autorelease pool ends, and the game's frame runs inside none: one ends with each frame here.
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
static void frame_scope(void)
{
    static _Thread_local void *scope;
    if (scope) objc_autoreleasePoolPop(scope);
    scope = objc_autoreleasePoolPush();
}

static void present_frame(struct d3d_state *s)
{
    swaps_forget();
    hitch_present_start = hitch_now();
    static uint32_t lightmap_logged, rebake_logged;
    if ((lightmap_reads != lightmap_logged || rebake_faces != rebake_logged) && frames % 300 == 0) {
        fprintf(stderr, "[metal] lightmaps: %lu pages, %u surfaces, %u texels claimed twice, %u draws read\n",
                lightmap_npages, lightmap_surfaces, lightmap_clashes, lightmap_reads);
        if (env_rebake)
            fprintf(stderr,
                    "[metal] rebake: %s, %u faces in (%u displacements), %u surfaces matched to none (%u no face with"
                    " the corner, %u not all three corners, %u copies, %u off whole texels, %u off the page)\n",
                    rebake_now && rebake_now->bake ? "baked" : "not baked yet", rebake_faces, rebake_disps, rebake_missed,
                    rebake_why[0], rebake_why[1], rebake_why[2], rebake_why[3], rebake_why[4]);
        lightmap_logged = lightmap_reads, rebake_logged = rebake_faces;
    }
    ensure_device();
    if (env_exposure && frames % 300 == 0 && frames && (long)frames >= env_bloom_at) {
        const float *eye = exposure_buffer().contents;
        fprintf(stderr, "[metal] eye: exposure %.2f, view brightness %.3f (typical %.3f)\n", eye[0], eye[1], EXPOSURE_REF);
    }
    bl_vgui_poll();  // the options' check box
    if (view_state == 1) {  // a frame with no view model or HUD
        post_run(s);
        if ((ao_result || post_result || taa_pending) && s->render_target[0] == s->back_buffer) pass(s);
    }
    view_state = 0, ao_result = nil, post_result = 0;
    if (rain_held.count) LOG_ONCE("[metal] rain: a frame's held draws dropped (no pass after its world view)\n");
    rain_dropped += rain_held.count > 0;
    rain_held = nil;
    planar_drop();  // planar test
    if (frames % 100 == 0 && (rain_drawn || rain_dropped)) {
        fprintf(stderr, "[metal] rain: of the last 100 frames, %d drawn after the upscaler (%d lit), %d dropped\n",
                rain_drawn, rain_lit, rain_dropped);
        rain_drawn = rain_lit = rain_dropped = 0;
    }
    world_finish();
    taa_frame_end();
    motion_frame_end();
    flush_clears(s);
    shadow_frame_start();
    if (env_rebake) bl_rebake_get(1, 1);  // a new map's shipped bake is read while its loading screen is up
    frames++;
    bl_cocoa_script_input(frames, game_window);
    struct obj *bb = s->back_buffer;
    id<MTLTexture> back = bb ? target_texture(bb) : nil;
    // A world view whose draws all waited for background builds is still one.
    if (frame_waiting && !frame_has_3d) frame_has_3d = last_3d;
    builds_finish();
    frame_waiting = 0;
    last_3d = frame_has_3d;
    if (back) compass_overlay(back);
    menu_frame = !frame_has_3d;
    // Upscaling: the next frame's world view drawn smaller (`back` above stays the window's).
    if (upscaler_next >= 0) upscaler = upscaler_next, upscaler_next = -1;
    if (quality_next >= 0) upscaler_quality = quality_next, quality_next = -1;
    world_res = WORLD_RES;
    world_bb = s->back_buffer, world_ds = s->auto_depth;
    NSUInteger ww, wh;
    int world_small = world_bb && world_size(target_full(world_bb), &ww, &wh);
    world_low = !menu_frame && world_small;
    world_after_menu = menu_frame && world_small;
    pause_state = s;
    frame_has_3d = 0;
    if (back) dark_check(back, frames);
    ue_hud_send(back);
    if (ue_play()) ue_scene_publish((uint32_t)frames);
    int between = back && fg_between(back);
    if (back && dump_this_frame(frames)) {
        const char *dir = getenv("BL_DUMP_DIR") ? getenv("BL_DUMP_DIR") : ".";
        char path[1024];
        snprintf(path, sizeof path, "%s/frame_%lu.png", dir, frames);
        write_png(read_target(back), back.width, back.height, path);
        if (env_hdr) {
            id<MTLTexture> pv = ao_texture(8, MTLPixelFormatBGRA8Unorm, back.width, back.height);
            hdr_draw(back, pv, 1);
            snprintf(path, sizeof path, "%s/frame_%lu_hdr.png", dir, frames);
            write_png(read_target(pv), back.width, back.height, path);
        }
        id<MTLTexture> off = last_offscreen_target ? target_texture(last_offscreen_target) : nil;
        if (off && off.pixelFormat == MTLPixelFormatRGBA16Unorm) {  // the shadow atlas (shadows)
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:off.width
                                                                                         height:off.height
                                                                                      mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            id<MTLTexture> c = [mtl newTextureWithDescriptor:td];
            uint32_t r[4] = {0, 0, (uint32_t)off.width, (uint32_t)off.height};
            stretch_draw(off, r, c, r, 0);
            off = c;
        }
        if (off && off.pixelFormat == MTLPixelFormatBGRA8Unorm) {
            snprintf(path, sizeof path, "%s/frame_%lu_rt.png", dir, frames);
            write_png(read_target(off), off.width, off.height, path);
        }
        if (between) {
            id<MTLTexture> pv = ao_texture(8, MTLPixelFormatBGRA8Unorm, fg_out.width, fg_out.height);
            uint32_t r[4] = {0, 0, (uint32_t)fg_out.width, (uint32_t)fg_out.height};
            stretch_draw(fg_out, r, pv, r, 0);
            snprintf(path, sizeof path, "%s/frame_%lu_between.png", dir, frames);
            write_png(read_target(pv), pv.width, pv.height, path);
        }
    }
    if (layer && back) {
        @autoreleasepool {
            // With frame generation the picture between the last frame and this one first
            // (the present thread spaces the two).
            id<MTLTexture> __strong *shown = shown_start(back.width, back.height);
            if (between) copy_to_shown(fg_out, shown[shown_pending.n++]);
            copy_to_shown(back, shown[shown_pending.n++]);
            static uint64_t stats_at;
            if (env_pacing_stats && frames % 600 == 0) {
                fprintf(stderr, "[present] last 600 frames: %u with a picture between; without: %u no world, %u reset, "
                        "%u size, %u screen; %.1f ms waiting for a slot; %u pictures shown in %.1f s\n",
                        fg_why[0], fg_why[1], fg_why[2], fg_why[3], fg_why[4], shown_wait_ns / 1e6,
                        shown_count, (hitch_now() - stats_at) / 1e9);
                memset(fg_why, 0, sizeof fg_why), shown_wait_ns = 0, shown_count = 0, stats_at = hitch_now();
            }
            next_frame();
        }
    } else {
        next_frame();
    }
    out_apply(s);
    if ((layer || ue_play()) && fps_max > 0) {
        // The game runs its loop flat out; with a window (or Unreal's), wait out the rest of
        // the frame instead of burning a core on frames nobody sees.
        static uint64_t next_ns;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), period = (uint64_t)(1e9 / fps_max);
        if (next_ns > now && next_ns - now <= period) {
            struct timespec ts = {0, (long)(next_ns - now)};
            nanosleep(&ts, NULL);
            next_ns += period;
        } else {
            next_ns = now + period;  // first frame, or behind by more than a frame
        }
    }
    if (env_shader_stats) {
        if (frame_build_ns > 2000000)
            fprintf(stderr, "[shaders] frame %lu: %.1f ms building\n", frames, frame_build_ns / 1e6);
        if (frames % 100 == 0)
            fprintf(stderr, "[shaders] total: %lu compiled early, %llu at draws; %.0f ms waiting in draws, %llu pipelines %.0f ms\n",
                    shaders_early, (unsigned long long)build_count[0], build_ns[0] / 1e6,
                    (unsigned long long)build_count[1], build_ns[1] / 1e6);
    }
    if (env_hitch > 0) {
        static uint64_t last;
        uint64_t now = hitch_now();
        double ms = last ? (now - last) / 1e6 : 0;
        // And every 100 frames, the mean frame and the part of it not waiting for the GPU.
        static double sum_ms, sum_wait;
        static int counted;
        sum_ms += ms, sum_wait += hitch_wait_ns / 1e6, counted++;
        if (frames % 100 == 0 && getenv("BL_HITCH")) {
            fprintf(stderr, "[cpu] frames to %lu: %.2f ms a frame, %.2f of it not waiting for the GPU\n", frames,
                    sum_ms / counted, (sum_ms - sum_wait) / counted);
            sum_ms = sum_wait = 0, counted = 0;
        }
        static unsigned long slow_from, slow_n;
        static double slow_ms, slow_tex, slow_build, slow_wait;
        if (ms > 100) {
            if (!slow_n) slow_from = frames;
            slow_n++, slow_ms += ms, slow_tex += hitch_tex_ns / 1e6, slow_build += frame_build_ns / 1e6;
            slow_wait += hitch_wait_ns / 1e6;
        } else if (slow_n) {
            if (slow_ms > 2000)
                fprintf(stderr,
                        "[hitch] frames %lu to %lu all slow: %.1f s (shaders %.1f, textures %.1f, waiting for the "
                        "GPU %.1f)\n",
                        slow_from, frames - 1, slow_ms / 1000, slow_build / 1000, slow_tex / 1000, slow_wait / 1000);
            slow_n = 0, slow_ms = slow_tex = slow_build = slow_wait = 0;
        }
        if (ms > env_hitch)
            fprintf(stderr,
                    "[hitch] frame %lu: %.1f ms (shaders %.1f, textures %.1f of which PBR maps %.1f, normal maps %.1f; "
                    "uploads %.1f; waiting for the GPU %.1f, present %.1f; %lu draws)\n",
                    frames, ms, frame_build_ns / 1e6, hitch_tex_ns / 1e6, hitch_pbr_ns / 1e6, hitch_detail_ns / 1e6,
                    hitch_upload_ns / 1e6, hitch_wait_ns / 1e6, (now - hitch_present_start) / 1e6, frame_draws);
        last = now;
    }
    hitch_tex_ns = hitch_pbr_ns = hitch_detail_ns = hitch_wait_ns = hitch_upload_ns = 0;
    void bl_hitch_frame(unsigned long frame);
    bl_hitch_frame(frames);
    frame_build_ns = 0;
    if (frames == 1 || frames % 100 == 0)
        fprintf(stderr, "[d3d9] frame %lu: %lu draws (%lu total), %d perspective\n", frames, frame_draws, draws, last_3d);
    frame_draws = 0;
    if (max_frames >= 0 && (long)frames >= max_frames) {
        fprintf(stderr, "[d3d9] %lu frames presented, stopping (BL_MAX_FRAMES)\n", frames);
        exit(0);
    }
}

void d3d_render_present(struct d3d_state *s)
{
    present_frame(s);
    frame_scope();
}

// GDI blits to the window (Bink draws movie frames this way when it has no DirectDraw
// surface). The pixels are 32-bit BGRX rows from a DIB section; `bottom_up` flips them.
// They are scaled into a persistent window-sized image, which is then presented, so
// the parts of the window a movie does not cover stay black. An upscaled copy of the
// movie's frame (movie_hires.m) is drawn in place of Bink's when there is one.
static void present_movie(const void *pixels, uint32_t w, uint32_t h, int bottom_up, const int32_t sr[4],
                          const int32_t dr[4])
{
    ensure_device();
    if (!layer) return;
    end_pass();
    static id<MTLTexture> src, screen;
    if (!src || src.width != w || src.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:w height:h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        src = [mtl newTextureWithDescriptor:td];
    }
    NSUInteger sw = (NSUInteger)layer.drawableSize.width, sh = (NSUInteger)layer.drawableSize.height;
    if (!sw || !sh) return;
    // A new movie (another frame size or place) starts on black. On Windows the window
    // is repainted between movies; here the last frame of the previous one would stay
    // around a smaller movie (the white Troika logo around the next, centred one).
    static int32_t last[6];
    int32_t now[6] = {(int32_t)w, (int32_t)h, dr[0], dr[1], dr[2], dr[3]};
    int fresh = memcmp(now, last, sizeof now) != 0;
    memcpy(last, now, sizeof now);
    if (!screen || screen.width != sw || screen.height != sh || fresh) {
        if (!screen || screen.width != sw || screen.height != sh) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:sw height:sh mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            td.storageMode = MTLStorageModePrivate;
            screen = [mtl newTextureWithDescriptor:td];
        }
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        rp.colorAttachments[0].texture = screen;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        [stat_render(rp, __func__) endEncoding];
    }
    // Overwriting src while the GPU still reads the previous frame from it would tear
    // that frame; at movie frame rates the GPU has long finished.
    for (uint32_t y = 0; y < h; y++)
        [src replaceRegion:MTLRegionMake2D(0, y, w, 1) mipmapLevel:0
                 withBytes:(const uint8_t *)pixels + (size_t)(bottom_up ? h - 1 - y : y) * w * 4 bytesPerRow:w * 4];
    // Clip both rectangles to their images, scaling the source with the destination.
    int32_t s0[4] = {sr[0], sr[1], sr[2], sr[3]}, d0[4] = {dr[0], dr[1], dr[2], dr[3]};
    if (resized_w && resized_h && (sw != resized_w || sh != resized_h))  // a resolution changed live
        for (int i = 0; i < 4; i++)
            d0[i] = (int32_t)lround(d0[i] * (double)(i & 1 ? sh : sw) / (i & 1 ? resized_h : resized_w));
    // A movie stretched over a whole window wider than 4:3 is shown at 4:3 with black
    // bars instead, which is how it looked on the 4:3 screens it was made for. That
    // includes the 720x480 one: DV-sized frames are 4:3 pictures with narrow pixels.
    // Centred movies drawn at their own size are left alone. BL_WIDESCREEN=stretch
    // keeps the game's stretch.
    if (env_widescreen && d0[0] <= 0 && d0[1] <= 0 && d0[2] >= (int32_t)sw && d0[3] >= (int32_t)sh &&
        (d0[2] - d0[0] != s0[2] - s0[0] || d0[3] - d0[1] != s0[3] - s0[1]) && sw * 3 > sh * 4 + sh / 25) {
        int32_t fit = (int32_t)(sh * 4 / 3), x0 = ((int32_t)sw - fit) / 2;
        d0[0] = x0, d0[1] = 0, d0[2] = x0 + fit, d0[3] = (int32_t)sh;
    }
    if (d0[2] <= d0[0] || d0[3] <= d0[1] || s0[2] <= s0[0] || s0[3] <= s0[1]) return;
    float kx = (float)(s0[2] - s0[0]) / (d0[2] - d0[0]), ky = (float)(s0[3] - s0[1]) / (d0[3] - d0[1]);
    if (d0[0] < 0) s0[0] -= (int32_t)(d0[0] * kx), d0[0] = 0;
    if (d0[1] < 0) s0[1] -= (int32_t)(d0[1] * ky), d0[1] = 0;
    if (d0[2] > (int32_t)sw) s0[2] -= (int32_t)((d0[2] - (int32_t)sw) * kx), d0[2] = (int32_t)sw;
    if (d0[3] > (int32_t)sh) s0[3] -= (int32_t)((d0[3] - (int32_t)sh) * ky), d0[3] = (int32_t)sh;
    for (int i = 0; i < 4; i++) {
        if (s0[i] < 0) s0[i] = 0;
        if (s0[i] > (int32_t)(i & 1 ? h : w)) s0[i] = (int32_t)(i & 1 ? h : w);
    }
    if (d0[2] <= d0[0] || d0[3] <= d0[1] || s0[2] <= s0[0] || s0[3] <= s0[1]) return;
    uint32_t su[4] = {(uint32_t)s0[0], (uint32_t)s0[1], (uint32_t)s0[2], (uint32_t)s0[3]};
    uint32_t du[4] = {(uint32_t)d0[0], (uint32_t)d0[1], (uint32_t)d0[2], (uint32_t)d0[3]};
    // The movie is the part of the frame the game blits (sr, within the frame); the
    // upscaled copy covers just that, at its own size.
    uint32_t mr[4];
    for (int i = 0; i < 4; i++) mr[i] = (uint32_t)MAX(0, MIN(sr[i], (int32_t)(i & 1 ? h : w)));
    id<MTLTexture> up = bl_movie_frame(mtl, pixels, w, h, bottom_up, mr);
    if (up) {
        double kx = (double)up.width / (mr[2] - mr[0]), ky = (double)up.height / (mr[3] - mr[1]);
        uint32_t uu[4];
        for (int i = 0; i < 4; i++) uu[i] = (uint32_t)lround(((double)su[i] - mr[i & 1]) * (i & 1 ? ky : kx));
        stretch_draw(up, uu, screen, du, 1);
    } else
        stretch_draw(src, su, screen, du, 1);
    static int movie, movie_frame;  // BL_MOVIE_DUMP=1: frame 60 of each movie as a PNG
    if (fresh) movie++, movie_frame = 0;
    if (++movie_frame == 60 && getenv("BL_MOVIE_DUMP")) {
        char path[1024];
        snprintf(path, sizeof path, "%s/movie_%d.png", env_dump_dir ? env_dump_dir : ".", movie);
        write_png(read_target(screen), screen.width, screen.height, path);
    }
    @autoreleasepool {
        id<MTLTexture> __strong *shown = shown_start(sw, sh);
        if (shown) copy_to_shown(screen, shown[shown_pending.n++]);
        next_frame();
    }
}

void d3d_render_present_pixels(const void *pixels, uint32_t w, uint32_t h, int bottom_up, const int32_t sr[4],
                               const int32_t dr[4])
{
    present_movie(pixels, w, h, bottom_up, sr, dr);
    frame_scope();
}

void d3d_render_stretch(struct obj *src, uint32_t src_rect, struct obj *dst, uint32_t dst_rect, uint32_t filter)
{
    if (!src || !dst) return;
    ensure_device();
    // Clears waiting on either run first: the copy reads the one and is not undone on the other.
    flush_clear_of(src), flush_clear_of(dst);
    end_pass();
    // Only GPU-side surfaces (render targets) are copied here.
    id<MTLTexture> a = src->gpu || (src->usage & 1) || (src->owner && src->owner->type == OBJ_DEVICE)
                       ? target_texture(src) : nil;
    id<MTLTexture> b = target_texture(dst);
    struct obj *bo = blank_of(dst);
    if (bo) bo->blank = 0;  // written now, in part or whole
    int depth = is_depth_format(src->format) || is_depth_format(dst->format);
    if (!a || (a.pixelFormat != b.pixelFormat && depth)) {
        LOG_ONCE("[metal] StretchRect between these surfaces is not supported yet\n");
        return;
    }
    uint32_t sr[4] = {0, 0, (uint32_t)a.width, (uint32_t)a.height}, dr[4] = {0, 0, (uint32_t)b.width, (uint32_t)b.height};
    // The game's pixels taken to the textures' (drawn larger or smaller, as set_viewport).
    if (src_rect) {
        memcpy(sr, bl_g2h(src_rect), 16);
        for (int i = 0; i < 4; i++) sr[i] = (uint32_t)lround(sr[i] * (double)(i & 1 ? a.height : a.width) / (i & 1 ? src->height : src->width));
    }
    if (dst_rect) {
        memcpy(dr, bl_g2h(dst_rect), 16);
        for (int i = 0; i < 4; i++) dr[i] = (uint32_t)lround(dr[i] * (double)(i & 1 ? b.height : b.width) / (i & 1 ? dst->height : dst->width));
    }
    if (sr[2] - sr[0] != dr[2] - dr[0] || sr[3] - sr[1] != dr[3] - dr[1]) {
        stretch_draw(a, sr, b, dr, filter != 1);  // D3DTEXF_POINT is 1; NONE and LINEAR filter
        return;
    }
    if (a.pixelFormat != b.pixelFormat) {  // deep-colour back buffer to an 8-bit texture, say
        stretch_draw(a, sr, b, dr, 0);
        return;
    }
    uint32_t w = sr[2] - sr[0] < dr[2] - dr[0] ? sr[2] - sr[0] : dr[2] - dr[0];
    uint32_t h = sr[3] - sr[1] < dr[3] - dr[1] ? sr[3] - sr[1] : dr[3] - dr[1];
    BLCompute *blit = stat_compute(__func__);
    [blit copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(sr[0], sr[1], 0)
               sourceSize:MTLSizeMake(w, h, 1) toTexture:b destinationSlice:0 destinationLevel:0
        destinationOrigin:MTLOriginMake(dr[0], dr[1], 0)];
    [blit endEncoding];
}

void d3d_render_color_fill(struct obj *surf, uint32_t rect, uint32_t color)
{
    if (rect) D3D_NOT_DONE("ColorFill of part of a surface (the whole of it is filled)");
    if (!surf) return;
    ensure_device();
    // Whole-surface fills only, as a clear of the next pass on it.
    end_pass();
    if (clear_color_target != surf) flush_clear_of(clear_color_target);  // another surface's waiting clear
    clear_color_target = surf;
    clear_color = MTLClearColorMake((color >> 16 & 255) / 255.0, (color >> 8 & 255) / 255.0, (color & 255) / 255.0,
                                    (color >> 24) / 255.0);
    struct d3d_state tmp;
    memset(&tmp, 0, sizeof tmp);
    tmp.render_target[0] = surf;
    tmp.viewport[2] = surf->width, tmp.viewport[3] = surf->height;  // the whole of it (shadow_spot)
    pass(&tmp);
    end_pass();
}

void d3d_image_changed(struct obj *surface)
{
    surface->dirty = 1;
    struct obj *tex = surface->owner;
    if (tex && tex->type != OBJ_DEVICE) tex->dirty = 1;
    if (tex && tex->type == OBJ_TEXTURE && tex->nsubs && tex->subs[0] == surface) tex->fills++;
    // A texture's top level, filled while the map loads: its upscale and normal map start
    // loading now on other threads, not one by one when first drawn. Only its first fill: one
    // filled again and again (a texture the game draws into) is not one of the files.
    if (mtl && tex && tex->type == OBJ_TEXTURE && tex->nsubs && tex->subs[0] == surface && !(tex->usage & 0x200) &&
        surface->mem && !env_prefetch_off && !tex->prefetched++) {
        const uint8_t *data = bl_g2h(surface->mem);
        if (!env_upscale_off)
            bl_hires_prefetch(mtl, tex->width, tex->height, tex->format, data, surface->pitch, tex->serial, tex->fills);
        pbr_prefetch(tex->width, tex->height, tex->format, data, surface->pitch);
        if (env_detail > 0)
            bl_detail_prefetch(mtl, tex->width, tex->height, tex->format, data, surface->pitch, tex->serial, tex->fills);
    }
}

void d3d_buffer_changed(struct obj *buffer) { buffer->dirty = 1; }
