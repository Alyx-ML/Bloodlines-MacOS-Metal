// Props remodelled (metal_render.m): a prop's mesh drawn as a new model made for it
// (tools/prop_revolve.py, tools/prop_pack.py), by the game's own shaders. The draw is
// recognised by its contents: the SHA-1 of its triangles' vertex numbers (u32, counted
// from the lowest), as tools/prop_pack.py computes it from the model file, then every
// position it uses checked against the original's, to 0.01 units (the game unpacks
// compressed models itself). build/remodels/index.txt lists "key triangles file"; a
// file is "BLPM", u32 vertex, triangle and original vertex counts, then per vertex
// position, normal and UV (8 floats), 3 u32 per triangle, and the original's positions
// (3 floats each, from its lowest vertex number on).
// Each new vertex takes every attribute of the game's own (its lighting, colours,
// weights...) interpolated from the nearest point of the original triangles, then the
// remodel's position, normal and UV. A relief remodel's colours (the game's lighting at
// the original's corners) are then smoothed across it (a "smooth" file in its folder).
// Brush remodels (files under brush/, tools/brush_panels.py: a door's faces with real
// panels) are keyed by the points the draw uses instead, as the game builds a brush
// model's indices anew every frame; their files list no original positions, and their
// tangents and binormals are turned with the remodel's normals.
// Face remodels (files under faces/<map>/<material, @ for />/, tools/brush_arches.py: a map's
// own faces, as the Asylum's arches) stand for one face each, keyed by its points, and are
// swapped in whatever draw holds that face: the draw's other faces are kept as they are.
#pragma once
#include <stddef.h>

#include "prop_smooth.h"

// Whether some listed mesh has this many triangles: the cheap test every draw takes.
int prop_remodel_listed(uint32_t ntris);

// 1 and out filled (out->moved and sharp unused), name set; 0 when the draw is no
// remodelled prop.
int prop_remodel(const struct prop_in *in, struct prop_out *out, char *name, size_t namelen);

// The same for brush remodels: whether one has this many triangles, the draw's key by its
// points (0 when its indices are past its positions), and the remodel for a draw.
int prop_remodel_brush_listed(uint32_t ntris);
uint64_t prop_remodel_brush_key(const struct prop_in *in);
// Whether a brush remodel is listed with this key and triangle count.
int prop_remodel_brush_known(uint64_t key, uint32_t ntris);
int prop_remodel_brush(const struct prop_in *in, struct prop_out *out, char *name, size_t namelen);

// Whether faces of this material ("materials/plaster/archa") have remodels: the draws
// worth asking prop_remodel_faces about.
int prop_remodel_face_material(const char *name);
// 1 and out filled (the draw's faces with every remodelled one swapped, *swapped of them,
// name the first's file); 0 when none of its faces is remodelled.
int prop_remodel_faces(const struct prop_in *in, struct prop_out *out, char *name, size_t namelen, uint32_t *swapped);
// Tests: the list read from this folder instead of the one beside the game.
void prop_remodel_use_dir(const char *dir);
