// The engine's animated light styles and dynamic lights, read from its globals each frame
// (bl_engine_lights.c). Call these on the game's thread: the first call asks the engine
// where its globals are, which runs guest code.
#ifndef BL_ENGINE_LIGHTS_H
#define BL_ENGINE_LIGHTS_H

// The engine's brightness for a style is its value over 264: 'm', the normal letter, is
// 12 * 22 = 264. A style with no string is 256.
enum { BL_LIGHT_STYLE_NORMAL = 264, BL_LIGHT_STYLES = 64 };

// dlight_t's flags: the light does not reach the world (lightmaps), or does not reach
// models.
enum { BL_DLIGHT_NO_WORLD = 1, BL_DLIGHT_NO_MODELS = 2 };

struct bl_dlight {
    float origin[3];  // in game units
    float radius;     // in game units, after the engine's decay this frame
    float color[3];   // linear; 1.0 is a byte of 255 at exponent 0
    int key;          // the key the game asked for the light with (often an entity index)
    int flags;        // BL_DLIGHT_*
    int style;        // the light style the light belongs to (bl_light_style)
    int entity;       // 1 for an entity light (cl_elights, models only), 0 for cl_dlights
};

// The style's current value (264 is normal brightness, 0 dark), or 256 when the engine's
// globals cannot be read yet or the style is out of range.
int bl_light_style(int style);

// The live dynamic lights, then the live entity lights, at most `max` of them; returns how
// many were written. A light is live while its radius is above 0 and its time to die has
// not passed the client's time.
int bl_dynamic_lights(struct bl_dlight *out, int max);

#endif
