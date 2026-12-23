// The Unreal Engine 5 version's play mode (BL_UE_PLAY=1, unreal/README.md): every model the
// game draws (people, the player's arms and weapons, doors, cars, props), as it poses it,
// and its lights, for Unreal to draw instead.
//
// A model is drawn a strip at a time, each strip's bones loaded in its own slots of the
// vertex shader's constants (c48 + 3 * slot: three rows of the matrix from the model's pose
// to the world). tools/ue_models.py lists every strip of every model in the game's files
// (build/ue_scene/index.txt: "key triangles model level checkx checky checkz material
// slot:bone,..."); a
// draw is a strip when the SHA-1 of its triangles' vertex numbers (u32, counted from the
// lowest; the first 16 hex digits) and its triangle count are one listed, and its lowest
// vertex is at the strip's check point, to 0.01 units (every level of detail is listed).
// Models that share parts (one body under several heads) list the same strips, so a strip
// names the models it can be part of (those whose part has the texture drawn, when the game's
// name for it is known: lookalikes differ only in their textures). Each frame the strips drawn to the back buffer are put
// together into runs, one a model drawn: a strip with a bone matrix already noted joins
// that strip's run; else the last run begun, if it is new to it and near; else it begins
// one. A run is the model, of those that have all its strips, with the fewest strips at that
// level of detail. The map's static props are left out (Unreal places those itself), and the
// frame is handed over in the shared memory "/bl_ue_scene" (struct ue_scene, then the
// models, each a struct ue_scene_model and its bones' matrices). seq is odd while it is
// being written.
// The map's brush entities (doors, lifts, windows: tests/ue_export's brush_<model>.obj) are
// drawn with their faces in their own space and the matrix to the world in the same
// constants (c48): a lightmapped draw whose first triangle's corners are all corners of one
// brush entity is that entity, the nearest to where its matrix puts it if several are alike.
// Faces: the game shapes a face (and the teeth and tongue behind it) with flexes every frame,
// skinning those parts itself and drawing them from dynamic buffers, already in the world.
// Such a draw is matched as a strip is, by its triangles and texture (not its check point,
// which flexes move), and handed over as drawn: its vertices in the world and its triangles,
// after the models (struct ue_scene_face, then its vertices, then its triangles). From then
// on that material's other strips (the back of the head, drawn as any strip) go with it, its
// vertices skinned here as the vertex shader would, so that Unreal draws the material whole.
#pragma once
#include <stdint.h>

#include "prop_smooth.h"

#define UE_SCENE_STYLES 64
#define UE_SCENE_LIGHTS 96
#define UE_SCENE_BRUSHES 256
#define UE_SCENE_BYTES ((size_t)8 << 20)
#define UE_SCENE_FACE_NAME 52

struct ue_scene_light {
    float origin[3], radius;  // game units
    float color[3];           // linear, 1 a byte of 255
    int32_t flags;            // 1 does not light the world, 2 does not light models, 4 an entity light
};

struct ue_scene_brush {
    uint32_t model;  // the map's model number
    float m[12];     // its matrix to the world, 3 rows of 4
};

struct ue_scene {
    char magic[4];  // "BLSC"
    volatile uint32_t seq;
    uint32_t frame, models, bytes, lights, brushes;  // bytes: of the models and faces after this header
    uint32_t faces;  // after the models
    uint32_t pad[8];
    float style[UE_SCENE_STYLES];  // each light style's brightness, 1 normal
    struct ue_scene_light light[UE_SCENE_LIGHTS];
    struct ue_scene_brush brush[UE_SCENE_BRUSHES];  // the brush entities drawn
};

struct ue_scene_model {
    uint32_t id;      // its line in build/ue_scene/models.txt, from 0
    uint32_t bones;   // the matrices after this, 12 floats each (3 rows of 4): bone 0 on
    uint32_t set[8];  // which bones the game gave this frame (bit b % 32 of set[b / 32]); the
                      // others' matrices are those of the lowest one given
};

// A part of a model drawn as the game shaped it, the models' (ue_scene_model) number model in
// this frame; nverts vertices follow (8 floats each: the world position and normal in game
// units and axes, then the texture coordinates), then ntris triangles (3 uint16 each, the
// vertices' numbers, padded to 4 bytes).
struct ue_scene_face {
    uint32_t model, nverts, ntris;
    char material[UE_SCENE_FACE_NAME];  // the material's name as the index has it (its texture's file name)
};

// Whether some strip has this many triangles: the cheap test every draw takes.
int ue_scene_listed(uint32_t ntris);
// The strip a draw is, or -1: a line of the index it matches, with UE_STRIP_TEXTURED when that
// line's material is `texture` (the game's name for the texture drawn, or NULL if not known),
// which then leaves out the models whose part this is with another texture.
#define UE_STRIP_TEXTURED (1 << 30)
int ue_scene_strip(const struct prop_in *in, const char *texture);
// A strip drawn to the back buffer, with the vertex shader's float constants: its run (the
// model drawn), or -1 when not noted (drawn again in another pass).
int ue_scene_note(int strip, const uint32_t (*vs_f)[4]);
// The strip a draw from dynamic buffers is, or -1: a line with its triangles whose material
// is the texture drawn (it must be known).
int ue_scene_dynamic_strip(const struct prop_in *in, const char *texture);
// Whether a strip's material is one whose faces go to Unreal (one seen drawn as a face).
int ue_scene_streamed(int strip);
// A strip's vertices as drawn, for Unreal: run the strip's (ue_scene_note), or -1 for a face
// drawn from dynamic buffers (whose run is found when the frame is handed over).
void ue_scene_face(int strip, int run, const struct prop_in *in, const uint32_t (*vs_f)[4]);
// The frame's models and lights to the shared memory, at the end of each frame.
void ue_scene_publish(uint32_t frame);
// The map the game opened (bl_bsp.c): its static props, and its name for the models seen.
void ue_scene_note_map(const char *host_path);
// Its surfaces once read (bl_bsp.c): the brush entities' corners.
struct bl_bsp_world;
void ue_scene_note_world(const struct bl_bsp_world *w);
// The brush entity a lightmapped draw is, or -1; noted when drawn to the back buffer.
int ue_scene_brush(const struct prop_in *in, const uint32_t (*vs_f)[4]);
void ue_scene_note_brush(int model, const uint32_t (*vs_f)[4]);
