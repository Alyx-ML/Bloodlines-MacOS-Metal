// D3D9 shader bytecode (vs_1_1-vs_2_x, ps_1_1-ps_2_x) to Metal Shading Language.
//
// Every vertex shader writes the same varyings (struct BLVarying) and every pixel
// shader reads them, so any pair links. Buffer and texture slots:
//   vertex:   [[buffer(0..15)]] vertex streams, [[buffer(16)]] constant zero stream,
//             [[buffer(20)]] float constants c[256], [[buffer(21)]] struct BLVSParams
//   fragment: [[buffer(0)]] float constants c[224], [[buffer(1)]] struct BLPSParams,
//             [[texture(n)]] / [[sampler(n)]] for sampler n
#pragma once
#include <stdint.h>

#define D3D_SHADER_MAX_INPUTS 16
#define D3D_SHADER_MAX_SAMPLERS 16

enum d3d_input_kind { D3D_IN_FLOAT, D3D_IN_UINT, D3D_IN_SINT };  // shader-side attribute type
enum d3d_tex_kind { D3D_TEX_2D = 2, D3D_TEX_CUBE = 3, D3D_TEX_3D = 4 };  // D3DSAMPLER_TEXTURE_TYPE

struct d3d_shader_info {
    int pixel, major, minor;
    // Vertex shaders: declared inputs v<n> by usage and usage index.
    uint32_t input_mask;
    uint8_t input_usage[D3D_SHADER_MAX_INPUTS], input_index[D3D_SHADER_MAX_INPUTS];
    // Pixel shaders: samplers read, and their declared type (0 if not declared, ps_1_x).
    uint32_t sampler_mask;
    uint8_t sampler_type[D3D_SHADER_MAX_SAMPLERS];
    int writes_depth;
    uint32_t color_outputs;  // pixel: oC<n> written (ps_1_x: bit 0)
    uint32_t const_read[8];  // float constants c<n> (n < 256) read, bit n; relative reads mark their base
    int const_relative;      // a float constant is read through an address register (c[a0.x + n])
    // Constants the shader defines. D3D applies them over the constants the game sets,
    // for relative addressing too, so the renderer writes them into the uploaded copy.
    int ndefs, ndefis, ndefbs;
    struct { uint32_t reg; uint32_t value[4]; } defs[64], defis[16];
    struct { uint32_t reg, value; } defbs[16];
};

// What the generated code depends on beyond the bytecode.
struct d3d_shader_variant {
    uint8_t input_kind[D3D_SHADER_MAX_INPUTS];   // vertex: enum d3d_input_kind per v<n>
    uint8_t tex_kind[D3D_SHADER_MAX_SAMPLERS];   // pixel: enum d3d_tex_kind per sampler (0 = 2D)
    uint8_t projected[D3D_SHADER_MAX_SAMPLERS];  // ps_1_x: divide texcoords by component 3 or 4 (0 = no)
    // Pixel: also write [[color(1)]] for screen-space reflections (metal_render.m ssr_run):
    // rgb what the shader's reflection cubemaps added to oc0, a how much a white cubemap
    // would add (the mean over rgb); for shaders without one, 0 0 0 and the material's
    // gloss (d3d_ps_params gloss).
    uint8_t reflection_info;
    // Pixel, with reflection_info: a character (metal_render.m skin_run) writes
    // [[color(1)]] as its light alone (the colour texture read as white) and -1, or
    // without a colour texture 0 0 0 -2. Skin 2 only marks the character: 0 0 0 -2 always.
    // 3: an eyeball, 0 0 0 -3 (for its highlight).
    uint8_t skin;
    // With skin 1: a normal map for the colour texture at [[texture(15)]] and the
    // camera and lights at [[buffer(3)]] (metal_render.m detail_lights): the light is
    // scaled by how the map's bumps turn towards the lights (tex_detail.m).
    uint8_t detail;
    // Vertex: also output the clip-space step to the position nudged along the normal
    // (BLVSOut.bln), the smooth normal detail maps are laid on.
    uint8_t smooth_normal;
    // Vertex, with smooth_normal: a post-tessellation function over the draw's triangles
    // ([[patch(triangle, 3)]]), each split finer and its points pushed out onto the curve
    // the three corners' normals describe (Phong tessellation), so round shapes (heads,
    // arms) lose their facets. Needs the view's projection at [[buffer(22)]]:
    // {alpha, beta, p00, p11}, clip z = alpha * w + beta.
    uint8_t tess;
    // Pixel, with detail: hair, whose shine is a band across the strands (ps_detail). 2
    // also fades it near what was drawn before it, whose depth is at [[texture(14)]].
    uint8_t hair;
    // Pixel: samplers (bit n) that read the shadow atlas (metal_render.m, shadows). Their
    // reads become one soft-shadow lookup, bl_shadow_soft, with its parameters (struct
    // d3d_shadow_params) in [[buffer(2)]].
    uint8_t shadow_receiver;
    // Pixel: a shadow caster drawn into the atlas. Its alpha becomes 1 - depth, how near
    // to the light the caster is, which those lookups read.
    uint8_t shadow_caster;
    // Pixel: samplers (bit n) that read a lightmap page (metal_render.m, lightmaps). Their
    // reads become bl_lightmap, a smooth (Catmull-Rom) read kept inside the
    // surface's rectangle of the page, which [[texture(13)]] holds for each of its texels.
    uint8_t lightmap;
    // Pixel, with lightmap: the lighting rebake (1; 2 with HDR, past white). Its light at
    // [[texture(16)]] (linear, the bake's scale times the page's size), the map's own steady
    // light as the game has it at [[texture(17)]] (linear, the page's size), and the bake's
    // shares of the three bump directions at [[texture(21)]] (1x1: none). Where texture(13)
    // marks a texel's rectangle as rebaked (0x8000 added to x0), the page is read as the new
    // light plus what the game adds to the page as it runs.
    uint8_t rebake;
    // Pixel: also write [[color(2)]] for the bounced light (metal_render.m ssil_run): the
    // surface's own colour, the first 2D texture it reads that is not a lightmap or
    // shadow (stage 0's with the fixed-function stages), alpha 1 (with albedo 2, a prop, its
    // tag, p.tag, for the contact shadows; 0.8 with 3, the map's own lightmapped surfaces, for the
    // bounced light; with 4, a decal on them, its own alpha, to blend it in over the wall's);
    // mid grey for one that reads none.
    uint8_t albedo;
    // Pixel: also write [[color(3)]] for the reflections (metal_render.m surface_texture):
    // the view-space normal, from the surface's slope (the view depth, in.fogz, across the
    // pixels) and, when d3d_ps_params pbr says so, bent by the PBRify normal map at
    // [[texture(12)]] (xyz the normal, a the roughness) read where the first plain 2D
    // texture is; a the roughness, -1 without a map. With a map the bumps also shade the
    // light: the map's lights at [[buffer(4)]] ([0].x their count, then four float4 each,
    // struct fog_light in metal_render.m). 2 also writes [[color(4)]] for the surface depth's
    // rounded edges (metal_render.m bevel_run): the view-space normal from the slope alone;
    // 3 writes it cleared instead (characters: no edges of theirs rounded).
    uint8_t surface;
    // Vertex: a character's own motion (metal_render.m, motion_draw): the body runs again
    // on last frame's constants at [[buffer(26)]], and the output is only the position
    // (as drawn) and both frames' clip positions without the offsets added to it (BLMVOut).
    uint8_t motion;
    // Pixel: the rain, lit by the light around it (metal_render.m, the rain after the
    // upscaler): the finished world view at [[texture(20)]], read over a wide patch round
    // the pixel, scales and tints the colour before the fog, so drops shine in front of
    // lamps and neon and all but go in the dark.
    uint8_t rain;
    // Hair strands (tex_detail.h bl_hair_mesh strand), drawn as points to capture them for
    // the renderer's own strand drawing (metal_render.m hair_run). Vertex: its clip
    // position as drawn and its smooth normal's clip step (BLVSOut.bln) to [[buffer(24)]]
    // (two float4 a vertex, by vertex id), a point one pixel big, the vertex id in
    // BLVSOut.bls.x. Pixel: its colour as lit and fogged to [[buffer(5)]] at that id, and
    // nothing drawn.
    uint8_t strand;
    // Vertex: a character's surface for the live lamps' shadow rays (metal_render.m, live
    // lamps): each vertex's world position, its clip position as the game made it times the
    // matrix in [[buffer(25)]] (four rows, then x: an offset onto the vertex id), to
    // [[buffer(24)]] at that offset plus its vertex id. Drawn with no rasterizing.
    uint8_t capture;
    // Vertex: hair the renderer's physics sways (metal_render.m, Jeanette's own fringe beside
    // her strands): [[buffer(24)]] holds the clip-space step of the whole swing (one float4,
    // written by the physics last frame), then a float per vertex id, its share of it.
    uint8_t sway;
    // Pixel: drawn for its depth alone (metal_render.m overlay_depth), kept where its alpha
    // is over a 4x4 ordered dither's threshold, so the effects that read the depth see a
    // see-through surface in proportion to how much of it shows.
    uint8_t dither;
    // Pixel: a see-through draw (posters, smoke, glass) over the surfaces also writes
    // [[color(4)]] as 0 0 0 and its alpha, which the renderer blends to take that much of
    // the surfaces' facing away under it (metal_render.m pipe_key disp 3), so what is laid
    // over a wall keeps its own edges instead of the wall's rounded ones.
    uint8_t disp_alpha;
    // Pixel: the world view's draws also write [[color(5)]], FSR 3's reactive mask (how
    // much a pixel is a see-through effect whose history should count less; metal_render.m
    // reactive_texture): 1 nothing (0, a solid surface), 2 its alpha, 3 its brightest
    // channel, 4 that times its alpha.
    uint8_t reactive;
};

// Soft shadows from the atlas (variant shadow_receiver): the atlas is seen as 8x8 cells
// of 128 texels, each pointing at the caster drawn over it.
struct d3d_shadow_cell {
    float z[4];     // the caster's light-space depth row: depth = dot(z.xyz, world) + z.w
    float rect[4];  // its viewport in the atlas, in texture coordinates (x0, y0, x1, y1)
    float k[4];     // world units per unit of depth, texture units per world unit, 1 if set, 0
};
struct d3d_shadow_params {
    float inv[4][4];  // the receiver's clip space to world, as rows
    float vp[4];      // its viewport: x, y, 1/width, 1/height
    float ndc[4];     // clip_y, half-pixel offsets x and y, penumbra per world unit of distance
    float lim[4];     // smallest penumbra (texture units), largest and search radius (world units), texel
    float show[4];    // x: 1 shows the blocker distance (red, 64 units), blockers found (green), penumbra (blue)
    struct d3d_shadow_cell cell[64];
};

// Pixel shader samplers that read a reflection cubemap: cube samplers whose result is
// not used as a vector (normalisation cubemaps are read with _bx2).
uint32_t d3d_shader_env_maps(const uint32_t *code);
// Pixel: the texture coordinate t<n> every read of the stage uses as it is (no
// projection, swizzle or arithmetic), or -1.
int d3d_shader_sample_coord(const uint32_t *code, int stage);
// Vertex: what output oT<out> is made from: 1 only ever a copy of input v<lm>; 2 v<lm>
// plus v<off> (bump-mapped lightmaps: the page's copies side by side), scaled or not by
// a constant; 0 anything else.
int d3d_shader_lightmap_coord(const uint32_t *code, int out, int lm, int off);
// Returns 0 on success, else fills err.
int d3d_shader_parse(const uint32_t *code, struct d3d_shader_info *info, char *err, int errlen);
// MSL source (malloc'd) with entry point bl_main; NULL and err on failure.
char *d3d_shader_msl(const uint32_t *code, const struct d3d_shader_variant *v, char *err, int errlen);

// Uniforms besides the float constants. Layouts match the MSL structs the
// translator emits (BL_PARAMS_MSL in d3d9_shader.c).
struct d3d_vs_params {
    int32_t i[16][4];
    uint32_t b[16];
    float inv_viewport[2];  // 1/width, 1/height: D3D9's half-pixel offset
    float clip_y;           // scale of the output y (widescreen correction; 1 = none)
    float color_max;        // the most od0 and od1's colours may be (1 as D3D9; more for the
                            // world view with HDR: metal_render.m setup_draw)
};

struct d3d_ps_params {
    int32_t i[16][4];
    uint32_t b[16];
    float bumpenv[8][4];      // BUMPENVMAT00, 01, 10, 11 per stage
    float bumpenv_l[8][4];    // BUMPENVLSCALE, BUMPENVLOFFSET
    float fog_color[4];
    float fog_start, fog_end, fog_density;
    uint32_t fog_mode;        // 0 off, 1 vertex (oFog), 2 linear, 3 exp, 4 exp2 (per pixel)
    float alpha_ref;
    uint32_t alpha_func;      // D3DCMPFUNC; 8 (ALWAYS) when alpha test is off
    float gloss;              // with reflection info and no cubemap: its a (metal_render.m material_gloss)
    float pbr;                // variant surface: 1 when [[texture(12)]] is the draw's PBRify map
    float view[4];            // variant surface: p00, p11, 2 / width and 2 / height of the target
    float bump;               // variant surface: how much the map's bumps shade the light (0 none)
    float metal;              // variant surface: how metallic the map's material is (0 to 1)
    float spec;               // variant surface: strength of the lights' shine on it (0 none)
    float pom;                // variant surface: parallax depth from the height map at [[texture(19)]],
                              // a share of the texture's size (0 none)
    float pom_dist;           // variant surface: view distance the parallax has faded out by
    float tag;                // variant albedo 2: which prop this is, the surfaces' colour's alpha
                              // (0.26 to 0.73, metal_render.m setup_draw)
    float out_max;            // the most oc0's colour may be (1, or more for the world view on the
                              // back buffer, which holds light above white: metal_render.m setup_draw)
    float stage_max;          // the most the fixed-function stages' colour may be (1 as D3D9; more
                              // for the world view with HDR)
    float out_gain;           // oc0's bright parts times up to this (1; more for the world view's
                              // glows with HDR: bl_gain)
    float wet;                // variant surface: how its material takes the rain (metal_render.m
                              // material_wet: 0 not at all, 1 a sheen, 2 puddles as well)
    float cavity;             // variant surface: how much the height map's low parts darken the
                              // colour, in any light (rock: metal_render.m material_rock; 0 none)
    float grain;              // variant surface: how much fine grain from the colour texture itself,
                              // read 4 times smaller, sharpens it where it is stretched past
                              // the screen's pixels (cliffs: metal_render.m material_rock; 0 none)
    float graze;              // variant surface: 1 for the ground (roads, pavements), whose parallax
                              // holds up looking along it, 0 the rest (ps_pom)
    float pom_max;            // variant surface: with graze, the most its parallax goes deep, in
                              // world units
    float glow;               // variant albedo: the material glows, 1 whole, 2 where its texture's
                              // alpha says, so the surfaces' colour marks it (bl_glow_tag; 0 not)
    float atest;              // the jittered world view: this frame's phase plus 1, for its cut-outs'
                              // alpha test (d3d9_shader.c ps_alpha_and_fog); 0 elsewhere
};

// Fixed-function pixel stages (draws with no pixel shader): the texture stage states
// that select the MSL d3d_ff_ps_msl emits. colorop 0 or 1 (DISABLE) ends the cascade.
struct d3d_ff_ps {
    uint8_t colorop[8], colorarg[8][3];  // arguments in D3D order: ARG0, ARG1, ARG2
    uint8_t alphaop[8], alphaarg[8][3];
    uint8_t resultarg[8], texcoord[8];
    uint8_t specular;  // SPECULARENABLE: add d1 at the end
};
uint32_t d3d_ff_ps_samplers(const struct d3d_ff_ps *k);  // stages that sample their texture
char *d3d_ff_ps_msl(const struct d3d_ff_ps *k, const struct d3d_shader_variant *v, char *err, int errlen);

// Fixed-function vertex stage (draws with no vertex shader); see d3d_ff_vs_msl.
struct d3d_ff_vs {
    uint8_t positiont;  // POSITIONT (already transformed, with RHW)
    uint8_t color[2];   // diffuse and specular present
    uint8_t tex_mask;   // texture coordinate sets present
};
char *d3d_ff_vs_msl(const struct d3d_ff_vs *k, char *err, int errlen);
