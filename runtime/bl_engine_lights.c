// The engine's animated light styles and dynamic lights, for the renderer to read each
// frame. Found by reading engine.dll (the same code in Unofficial Patch 11.1 and 12.0):
//   - R_AnimateLight (0x20076EB0) walks the 64 light styles cl_lightstyle (0x2020BAF0,
//     0x44 bytes each: the string's length, then the string) at ten frames a second of
//     cl.time (0x20314890, a double). A style with no string gets 256; any other gets
//     (letter - 'a') * 22 in d_lightstylevalue (0x20A6DCB0, 64 ints), and the frame it
//     changed in d_lightstyleframe (0x20A6CAD0). The lightmap and prop lighting
//     (0x20077B90, 0x2004DDC0) scale by the value times the lightmap colour scale (normally
//     1) over 264, so 'm' is normal brightness.
//   - CL_AllocDlight (0x20027740, IVEfx slot 4) hands out cl_dlights (0x201DB568, 32 of
//     0x40 bytes): first the light with the same key, else the first whose time to die is
//     before cl.time, else the first; it sets the light's bit in r_dlightchanged
//     (0x20A6C8FC) and r_dlightactive (0x20A6C900). CL_AllocElight (0x20027800, slot 5)
//     does the same for cl_elights (0x2020CD80, 64 of 0x40 bytes), which only models use.
//   - CL_DecayLights (0x20027870) takes decay * frame time off each light's radius, clears
//     the radius of one past its time to die, and makes r_dlightactive the lights whose
//     radius is still above 0.
// dlight_t (0x40 bytes) is: +0x00 flags (1 not on the world, which R_PushDlights at
// 0x20077370 skips; 2 not on models, which the model lighting skips), +0x04 origin, +0x10
// radius, +0x14 colour (red, green, blue bytes and a signed exponent), +0x18 time to die,
// +0x1C decay, +0x20 minimum light, +0x24 key, +0x28 style, +0x2C spot direction, +0x38 and
// +0x3C the spot's inner and outer angles (0 for a point light). The model lighting
// (0x200AB7E0) makes each colour channel byte * power2_n[128 + exponent], and power2_n
// holds 2^(i - 128) / 255.
//
// The engine's data is not at the DLL's addresses in the recompiled module, but each
// section keeps its layout, so every global sits at the same distance from the others.
// The engine's CreateInterface("VEngineEffects001") returns the effects object
// (0x21198888 in the DLL, in the same .data section), and the distance from there gives
// the rest.
#include <math.h>
#include <stdint.h>

#include "bl_engine_lights.h"
#include "bl_vm.h"

extern char engine_CreateInterface[];

// The DLL's addresses of what is read here.
enum {
    EFX_OBJECT = 0x21198888,
    CL_TIME = 0x20314890,
    LIGHTSTYLE_VALUE = 0x20A6DCB0,
    DLIGHTS = 0x201DB568,
    ELIGHTS = 0x2020CD80,
    DLIGHT_ACTIVE = 0x20A6C900,
};
enum { MAX_DLIGHTS = 32, MAX_ELIGHTS = 64, DLIGHT_SIZE = 0x40 };

// The distance from the DLL's address of an engine global to its guest address, once known.
static uint32_t shift;
static int found;

static int find_globals(void)
{
    if (found) return 1;
    void *cpu = bl_thread_cpu;
    if (!cpu) return 0;
    static uint32_t name;
    if (!name) name = bl_guest_strdup("VEngineEffects001");
    if (!name) return 0;
    // CreateInterface(name, return code), cdecl. Before the engine is loaded it answers 0,
    // and the next call asks again.
    uint32_t args[2] = { name, 0 };
    uint32_t efx = bl_call_guest(cpu, bl_h2g(engine_CreateInterface), BL_CDECL, 0, 2, args);
    if (!efx) return 0;
    shift = efx - EFX_OBJECT;
    found = 1;
    return 1;
}

static const void *engine_global(uint32_t dll_addr) { return bl_g2h(dll_addr + shift); }

int bl_light_style(int style)
{
    if (style < 0 || style >= BL_LIGHT_STYLES || !find_globals()) return 256;
    return ((const int32_t *)engine_global(LIGHTSTYLE_VALUE))[style];
}

// The live lights of the `count` in `table`, into out from out[n]; returns the new count.
static int add_lights(struct bl_dlight *out, int n, int max, uint32_t table, int count, int entity,
                      double now)
{
    // The active mask only covers cl_dlights.
    uint32_t active = entity ? ~0u : *(const uint32_t *)engine_global(DLIGHT_ACTIVE);
    const uint8_t *base = engine_global(table);
    for (int i = 0; i < count && n < max; i++) {
        const uint8_t *d = base + i * DLIGHT_SIZE;
        const float *f = (const float *)d;
        float radius = f[4], die = f[6];
        if (!(active & (1u << (i & 31))) || !(radius > 0) || (double)die < now) continue;
        struct bl_dlight *o = &out[n++];
        o->origin[0] = f[1], o->origin[1] = f[2], o->origin[2] = f[3];
        o->radius = radius;
        int exponent = (int8_t)d[0x17];
        for (int c = 0; c < 3; c++) o->color[c] = ldexpf(d[0x14 + c] / 255.0f, exponent);
        o->flags = *(const int32_t *)d;
        o->key = *(const int32_t *)(d + 0x24);
        o->style = *(const int32_t *)(d + 0x28);
        o->entity = entity;
    }
    return n;
}

int bl_dynamic_lights(struct bl_dlight *out, int max)
{
    if (!out || max <= 0 || !find_globals()) return 0;
    double now = *(const double *)engine_global(CL_TIME);
    int n = add_lights(out, 0, max, DLIGHTS, MAX_DLIGHTS, 0, now);
    return add_lights(out, n, max, ELIGHTS, MAX_ELIGHTS, 1, now);
}
