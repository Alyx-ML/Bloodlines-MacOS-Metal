// Denoises a bake (lm_bake.h) with Open Image Denoise's lightmap filter, ahead of time only
// (tests/bake_maps, bake_view): the game never links it. The library is Intel's own macOS
// arm64 build (Blender's leaves the lightmap filter out), unpacked into build/oidn from
// github.com/RenderKit/oidn/releases (oidn-2.5.0.arm64.macos.tar.gz); BL_OIDN_LIB for
// another copy. Opened when first needed.
#pragma once
#include "lm_bake.h"

// The flat light and the three bump directions, each laid out face by face in an atlas
// (every face with a border of its own edge luxels, so faces do not run into each other)
// and filtered. 0 with err set when the library cannot be opened or the filter fails.
int bl_bake_denoise(struct bl_bake *b, const struct bl_bsp_world *w, char *err, int errlen);
