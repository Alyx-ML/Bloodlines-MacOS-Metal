// The lighting rebake: a map's lightmaps baked again on the GPU from its own lights and
// surfaces (bl_bsp_world_load), with `scale` times the luxels along each side,
// ray-traced shadows (Metal's ray tracing, which M1 runs without hardware for it) and
// several bounces. The lights are taken from the world lights lump the map compiler (vrad)
// left and fall off as it computed them, except as real light would: lamps fade out
// smoothly past their radius instead of stopping at it, and the dim blue fill lights that
// stood in for bounced light are turned off (lm_bake.m, bl_bake_map's lights). Bounced
// light takes each texture's reflectivity, as vrad's does.
//
// Every lit face is baked: the world's, brush entities' and displacements' (the outdoor
// ground, its luxels on the displaced surface). Shadows come from the world (not its
// water, see-through materials or unseen faces), displacements, func_brush entities and
// props, as the map compiler's did, not from other brush entities (props: bl_props.h, box props as boxes, others with their collision models or visible
// meshes); props give back their colour times the light where
// a bounce ray from a luxel meets them (they have no luxels of their own). Luxels that sit
// inside something (a prop or brush standing on their face) take the light of the nearest
// ones on their face that do not. Lights with a style (ones that switch or flicker)
// are left out: the renderer keeps what the game's own lightmaps have of them.
#pragma once
#import <Metal/Metal.h>
#include "bl_bsp.h"

struct bl_bake_face {
    int offset;  // first luxel in bl_bake.light; -1: not baked
    int w, h;    // luxels: (size + 1) * scale along each side, row by row: each of the map's
                 // luxels split into scale x scale, so luxel x sits at lightmap s = mins +
                 // (x + 0.5) / scale - 0.5 and the bake drops into a page `scale` times the
                 // size of the game's, texel for texel
};
struct bl_bake {
    int scale;
    int nluxels;
    struct bl_bake_face *faces;  // one per world face
    uint32_t (*light)[4];        // per luxel: flat, then the three bump directions; linear light
                                 // packed as RGB9E5 (bl_bake_unpack, MTLPixelFormatRGB9E5Float)
    uint32_t (*bounce)[4];       // the same less the lamps' own light (bl_bake_lamp), which the
                                 // renderer adds each frame (metal_render.m, live lamps); NULL: not made
    double seconds;
    int cached;                  // read from the shipped file, not baked
    char summary[512];
};
// The scale a map is baked at (tests/bake_maps): 4, or less where 4 would pass 8 million luxels
// (the biggest maps: 2).
int bl_bake_scale(const struct bl_bsp_world *w);
struct bl_bake *bl_bake_map(id<MTLDevice> dev, const struct bl_bsp_world *w, int scale, int bounces, char *err,
                            int errlen);
void bl_bake_free(struct bl_bake *b);
// The bump directions of a face, in world space, as vrad builds them from its texture axes.
void bl_bake_bump_normals(const struct bl_bsp_world *w, const struct bl_bsp_face *f, float out[3][3]);
// Decodes one of the map's RGBE lightmap samples to linear light.
void bl_bake_rgbe(const uint8_t *s, float out[3]);
uint32_t bl_bake_pack(const float rgb[3]);
void bl_bake_unpack(uint32_t v, float rgb[3]);

// The bakes ship with the game (build/lightmaps, made ahead of time by tests/bake_maps); the
// game never bakes. bl_bake_shipped: the one for a map, or NULL (none, or not made from the
// map as it is now). bl_bake_ship stores one. path: the file's, either way.
// Each bake is two files: the light (`<map>.bake`) and the light less the lamps' own
// (`<map>.bounce.bake`, from bake->bounce); bl_bake_shipped reads the bounce file into
// bounce where it is there.
struct bl_bake *bl_bake_shipped(const char *map, const struct bl_bsp_world *w, char *path, size_t cap);
int bl_bake_ship(const char *map, const struct bl_bake *b, const struct bl_bsp_world *w, char *path, size_t cap);

// The lamps: the steady point and spot lights with a fixture (a lamp you can see:
// bl_bsp_worldlight's fixture; the hidden fills stay in the bake), whose light the renderer can give each frame
// instead of the bake (bake->bounce leaves it out). As the bake gives off their light:
// origin and type; intensity (times BAKE_LAMP for a fixture, 0 for a blue fill with none);
// normal (where a spot points); stopdot, stopdot2, exponent, reach (radius times
// BAKE_REACH; 0 none); attenuation. A spot shaped as a real fixture's light (bl_ies) has
// n[3] that shape's number plus 1 and i[3] the shape's degrees per degree off its axis.
struct bl_bake_light { float o[4], i[4], n[4], sp[4], att[4]; };
// Measured light fixtures' light (tools/ies_table.py, ies_profiles.h): per shape, how bright
// at each whole degree off its axis (0 to 180, 1 at its peak), and past which degree it is
// under 2% of that.
#define BL_IES_N 3
#define BL_IES_STEPS 181
extern const float bl_ies[BL_IES_N][BL_IES_STEPS];
extern const float bl_ies_cut[BL_IES_N];
int bl_bake_lamp(const struct bl_bsp_worldlight *l);
// The map's lamps, into out (w->nlights at most); returns how many.
int bl_bake_lamps(const struct bl_bsp_world *w, struct bl_bake_light *out);

// The open map's surfaces as rays meet them while the game draws (rc_run in metal_render.m):
// the bake's occluders (the world, displacements, brush entities and props, build_geo) in one
// acceleration structure, and what glows in one more: the world's faces and the static
// props' parts whose materials are drawn unlit or lit from within (signs, lit windows:
// bl_bsp_world's glow), with their textures' small copies. The lamps' light is the bake's; what
// the glowing surfaces give off, which the bake leaves out, is traced each frame by radiance
// cascades: cascade c's rays are BL_RC_N0 << c to a side of directions and reach from
// bl_rc_reach(c - 1) to bl_rc_reach(c). Built as the map opens; no light is worked out.
#define BL_RC_CASCADES 4
#define BL_RC_N0 4         // cascade 0's directions to a side (octahedral, equal area)
#define BL_RC_T0 12.0f     // cascade 0's rays reach this far, each next one 4 times further
float bl_rc_reach(int c);  // where cascade c's rays end (and c + 1's start)
struct bl_trace {
    id<MTLAccelerationStructure> accel;  // the occluders
    id<MTLBuffer> faces;     // per world face, then one for the props (lit 2): the bake's GF
    id<MTLBuffer> tri_face;  // per occluding triangle its face
    id<MTLBuffer> tris;      // per occluding triangle its corners' lightmap coordinates and facing (TD)
    id<MTLAccelerationStructure> glow_accel;  // the glowing triangles, the world's (nglow) then the props' (nil: none)
    id<MTLBuffer> glow_tris;                  // per one its corners' texture coordinates, which texture, how it glows (GP)
    id<MTLTexture> glow_textures;             // the glowing textures' small copies (bl_glow's), a slice each, with levels
    id<MTLBuffer> lamps;                      // the lamps (struct bl_bake_light, bl_bake_lamps), for the live lamps
    // For the traced reflections, what a ray meets looks like: per occluding triangle its
    // corners' texture coordinates, its texture in world_textures (~0: none, a prop's) and
    // that texture's small-copy texels per unit (TT); the world faces' textures' small copies
    // (BL_SMALL_TEX, a slice each, with levels); and each luxel's flat light (bl_bake light's
    // first, RGB9E5), the faces (faces) giving each one's first luxel and size.
    id<MTLBuffer> tri_tex, light;
    id<MTLTexture> world_textures;
    int nfaces, nglow, nglow_tris, nlamps, scale;
    NSArray *keep;           // what the structure was built from
};
struct bl_trace *bl_trace_build(id<MTLDevice> dev, const struct bl_bsp_world *w, const struct bl_bake *b,
                                const char *bsp_path, char *err, int errlen);
void bl_trace_free(struct bl_trace *t);

// The open map's rebake, for the renderer (metal_render.m, lightmaps). Each map comes with
// its path as the game opens it (bl_map_note); the first ask with start set takes its
// surfaces on a thread of its own and, with bake set, reads its shipped bake
// (bl_bake_shipped; bake NULL where there is none, looked set); without bake: the map
// alone, for its own samples. gen counts the maps opened, so the renderer can tell a bake
// is for the map it draws.
struct bl_rebake {
    int gen;
    struct bl_bsp_world *world;
    struct bl_bake *bake;
    int looked;  // the shipped bake was looked for
    struct bl_trace *trace;  // with the Global Illumination, a bake with its bounce or the traced reflections: the
                             // map's surfaces for rays (bl_trace_build)
    int tracing, tried, gone;  // a trace being built for it (bl_rebake_want_trace), or was; freed once that is done
};
void bl_map_note(struct bl_bsp_world *w, const char *host_path);
// The open map once it is ready, else NULL; good until the map after next opens.
const struct bl_rebake *bl_rebake_get(int start, int bake);
int bl_rebake_gen(void);
// Builds the open map's trace, on a thread of its own, where its bake has none yet (the
// traced reflections turned on after it opened).
void bl_rebake_want_trace(void);
// The renderer's (metal_render.m): whether the reflections are traced (the options' "Raytraced
// Reflections", which turns the reflections on by itself), so a map's trace is built as it opens.
int bl_render_traces_reflections(void);
// Whether the Global Illumination is on (the options' "Global Illumination"), which traces the
// light from what glows out of its sight (metal_render.m, radiance cascades).
int bl_render_gi(void);
