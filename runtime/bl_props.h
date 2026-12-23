// A map's static props as shadow casters, for the lighting rebake: each prop that casts
// shadows (not flagged otherwise) placed in the world as the map compiler (vrad) cast
// their shadows: box props (solid type 3) as their model's box, others as their collision
// model (.phy), or their visible mesh when they have none. The models come from the player's own game files: the mod's and
// then the game's own folder, loose files before the .vpk archives.
#pragma once
#include <stdint.h>

struct bl_props {
    float (*tris)[3][3];  // world space
    float (*refl)[3];     // each triangle's colour: its model's textures' mean (x < 0: unknown)
    int *owner;           // each triangle's prop, its number in the map's static props lump
    int ntris;
    int ncolour;          // props whose colour was read
    int nprops;           // static props in the map
    int nshadow;          // of those, ones that cast shadows
    int nfound;           // of those, ones whose shape was read
    int nbox;             // of those, box props, shaped by their model's box
    int nmesh;            // of those, ones with no collision model, shaped by their visible mesh
};
// From the .bsp at bsp_path (its contents: file, size bytes); NULL with err filled when
// the static props lump cannot be read.
struct bl_props *bl_props_load(const char *bsp_path, const uint8_t *file, long size, char *err, int errlen);
// The same with each prop shaped by its visible mesh where it has one (its remodel's, from
// build/remodels, when it is remodelled), for the object shadows (metal_render.m), which
// should match what is drawn.
struct bl_props *bl_props_load_visible(const char *bsp_path, const uint8_t *file, long size, char *err, int errlen);
void bl_props_free(struct bl_props *p);

// The glowing parts of a map's static props (signs, lit windows: meshes whose material is
// drawn unlit or lit from within, as bl_materials_see_through tells), every prop's, placed
// in the world, with their texture coordinates, for the traced light (lm_bake.h, bl_trace).
// NULL where the static props lump cannot be read.
#define BL_SMALL_TEX 64
struct bl_glow {
    float (*tris)[3][3];    // world space
    float (*uv)[3][2];      // each corner's texture coordinates
    uint8_t *kind;          // 1 glows whole, 2 where its texture's alpha says
    uint16_t *tex;          // its texture, in textures
    int ntris, ntextures;
    char (*textures)[128];  // texture names, materials/... in lower case (the world's glowing ones added, bl_glow_texture)
    // Small copies of the textures (bl_glow_read): each one's top level averaged down to
    // BL_SMALL_TEX x BL_SMALL_TEX, RGBA; read[i] 0 where it could not be read.
    uint8_t (*small)[BL_SMALL_TEX * BL_SMALL_TEX * 4];
    uint8_t *read;
};
struct bl_glow *bl_props_glow(const char *bsp_path, const uint8_t *file, long size);
// The number in g's textures of the texture `name` (materials/...), added if new.
int bl_glow_texture(struct bl_glow *g, const char *name);
// Reads the small copies of g's textures from the player's game files (.tth and .ttz).
void bl_glow_read(struct bl_glow *g, const char *bsp_path);
void bl_glow_free(struct bl_glow *g);
// Which of a map's materials let light through, as the map compiler's lighting did: the
// alpha-tested and translucent ones ($alphatest, $translucent; a patch material's own or
// the one it includes), though the map's own flags may not say so (grates). names: the n
// materials as the map names them (without materials/ and .vmt); out: 1 for each such one,
// with 2 added for those that glow whole (drawn unlit, UnlitGeneric) or 4 for those that glow
// where their texture's alpha says ($selfillum). base (or NULL): each one's texture
// ($basetexture, lower case, without materials/; "" none).
void bl_materials_see_through(const char *bsp_path, const char *const *names, int n, uint8_t *out, char (*base)[128]);
