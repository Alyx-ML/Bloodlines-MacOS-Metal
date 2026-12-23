// The room's echo, traced. Steam Audio (third_party/steamaudio, loaded with dlopen)
// takes the map's surfaces, each with a sound material guessed from its texture's name,
// and four times a second traces rays from where the camera is out through them and back.
// What comes back is the room's echo as an impulse response: how loud, how long and from
// which way the sound returns there.
//
// It takes the place of the engine's room effect (its DSP presets). The engine's mixer
// paints each sound's echo share into a room buffer (more for far sounds, none for those
// marked dry, such as the music) and runs the room effect on it (DSP_Process, engine
// 0x2012F310, hooked: bl_engine_DspProcess). That buffer is now run through the traced
// echo, which is added to it. The Environmental Effects box (dsp_on) turns it off as it
// turned the presets off; the engine's other effects (underwater, facing away, speaker)
// are unchanged.
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

#include "../../third_party/steamaudio/include/phonon.h"
#include "bl_bsp.h"
#include "bl_vm.h"
#include "llasm_cpu.h"

#define TA_RATE 44100
#define TA_FRAME 1024
#define TA_ORDER 1
#define TA_CHANNELS 4       // (order + 1)^2
#define TA_SECONDS 2.0f
#define TA_RAYS 8192
#define TA_BOUNCES 16
#define TA_METRES 0.0254f   // a map unit is an inch
// The echo's level against the room buffer: the traced response is for a sound at the
// listener's own place at full strength (its peaks about three times its input's).
#define TA_WET 0.5f

// --- the library ----------------------------------------------------------------

#define TA_FUNCS(X)                                                                                          \
    X(IPLerror, iplContextCreate, (IPLContextSettings *, IPLContext *))                                    \
    X(IPLerror, iplHRTFCreate, (IPLContext, IPLAudioSettings *, IPLHRTFSettings *, IPLHRTF *))             \
    X(IPLerror, iplSceneCreate, (IPLContext, IPLSceneSettings *, IPLScene *))                              \
    X(void, iplSceneRelease, (IPLScene *))                                                                 \
    X(void, iplSceneCommit, (IPLScene))                                                                    \
    X(IPLerror, iplStaticMeshCreate, (IPLScene, IPLStaticMeshSettings *, IPLStaticMesh *))                 \
    X(void, iplStaticMeshAdd, (IPLStaticMesh, IPLScene))                                                   \
    X(void, iplStaticMeshRelease, (IPLStaticMesh *))                                                       \
    X(IPLerror, iplSimulatorCreate, (IPLContext, IPLSimulationSettings *, IPLSimulator *))                 \
    X(void, iplSimulatorSetScene, (IPLSimulator, IPLScene))                                                \
    X(void, iplSimulatorSetSharedInputs, (IPLSimulator, IPLSimulationFlags, IPLSimulationSharedInputs *))  \
    X(void, iplSimulatorCommit, (IPLSimulator))                                                            \
    X(void, iplSimulatorRunReflections, (IPLSimulator))                                                    \
    X(IPLerror, iplSourceCreate, (IPLSimulator, IPLSourceSettings *, IPLSource *))                         \
    X(void, iplSourceAdd, (IPLSource, IPLSimulator))                                                       \
    X(void, iplSourceSetInputs, (IPLSource, IPLSimulationFlags, IPLSimulationInputs *))                    \
    X(void, iplSourceGetOutputs, (IPLSource, IPLSimulationFlags, IPLSimulationOutputs *))                  \
    X(IPLerror, iplReflectionEffectCreate,                                                                 \
      (IPLContext, IPLAudioSettings *, IPLReflectionEffectSettings *, IPLReflectionEffect *))              \
    X(IPLAudioEffectState, iplReflectionEffectApply,                                                       \
      (IPLReflectionEffect, IPLReflectionEffectParams *, IPLAudioBuffer *, IPLAudioBuffer *, IPLReflectionMixer)) \
    X(IPLerror, iplAmbisonicsDecodeEffectCreate,                                                           \
      (IPLContext, IPLAudioSettings *, IPLAmbisonicsDecodeEffectSettings *, IPLAmbisonicsDecodeEffect *))  \
    X(IPLAudioEffectState, iplAmbisonicsDecodeEffectApply,                                                 \
      (IPLAmbisonicsDecodeEffect, IPLAmbisonicsDecodeEffectParams *, IPLAudioBuffer *, IPLAudioBuffer *))

#define TA_DECLARE(ret, name, args) static ret(*p_##name) args;
TA_FUNCS(TA_DECLARE)

static int load_library(void)
{
    char exe[1024], dir[1024], path[1200];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n) || !realpath(exe, dir)) return 0;
    char *slash = strrchr(dir, '/');
    if (slash) *slash = 0;
    // The game is native/build/tests/boot; the library native/third_party/steamaudio.
    snprintf(path, sizeof path, "%s/../../third_party/steamaudio/libphonon.dylib", dir);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        fprintf(stderr, "[audio] traced echo: Steam Audio not loaded (%s)\n", dlerror());
        return 0;
    }
#define TA_LOAD(ret, name, args)                                                     \
    if (!(p_##name = (ret(*) args)dlsym(h, #name))) {                                \
        fprintf(stderr, "[audio] traced echo: Steam Audio has no %s\n", #name);      \
        return 0;                                                                    \
    }
    TA_FUNCS(TA_LOAD)
    return 1;
}

// --- state ----------------------------------------------------------------------

static IPLContext ctx;
static IPLHRTF hrtf;
static IPLSimulator sim;
static IPLSource source;
static IPLReflectionEffect reflect;
static IPLAmbisonicsDecodeEffect decode;
static atomic_int ready;  // the above made (once); read by the mixer

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wake = PTHREAD_COND_INITIALIZER;
// A new map's mesh, waiting for the simulation thread (lock held to touch).
static IPLVector3 *new_verts;
static IPLTriangle *new_tris;
static IPLint32 *new_mats;
static int new_nverts, new_ntris, new_count;
static char new_name[128];
// The listener (camera), in Steam Audio's space: right, up, ahead, origin.
static IPLCoordinateSpace3 listener;
static int listener_known;  // since the current map was noted
static atomic_int traced;  // a simulation has run for the current map (read by the mixer)
// When the mixer last ran the room buffer through the echo (milliseconds on now()'s clock):
// nothing is traced while no sound is asking for it (menus, a pause, the box unticked).
static _Atomic int64_t wanted_ms;
static int stopping;  // the game is exiting (lock held to touch)

// Map space (x forward, y left, z up, inches) to Steam Audio's (y up, -z ahead, metres).
static IPLVector3 to_ipl(const float p[3], float scale)
{
    return (IPLVector3){p[0] * scale, p[2] * scale, -p[1] * scale};
}

// --- materials --------------------------------------------------------------------

// Steam Audio's own material table: absorption (low, mid, high), scattering, transmission.
static const IPLMaterial materials[] = {
    {{0.10f, 0.20f, 0.30f}, 0.05f, {0.100f, 0.050f, 0.030f}},  // 0 generic
    {{0.03f, 0.04f, 0.07f}, 0.05f, {0.015f, 0.015f, 0.015f}},  // 1 brick
    {{0.05f, 0.07f, 0.08f}, 0.05f, {0.015f, 0.002f, 0.001f}},  // 2 concrete
    {{0.01f, 0.02f, 0.02f}, 0.05f, {0.060f, 0.044f, 0.011f}},  // 3 ceramic
    {{0.60f, 0.70f, 0.80f}, 0.05f, {0.031f, 0.012f, 0.008f}},  // 4 gravel
    {{0.24f, 0.69f, 0.73f}, 0.05f, {0.020f, 0.005f, 0.003f}},  // 5 carpet
    {{0.06f, 0.03f, 0.02f}, 0.05f, {0.060f, 0.044f, 0.011f}},  // 6 glass
    {{0.12f, 0.06f, 0.04f}, 0.05f, {0.056f, 0.056f, 0.004f}},  // 7 plaster
    {{0.11f, 0.07f, 0.06f}, 0.05f, {0.070f, 0.014f, 0.005f}},  // 8 wood
    {{0.20f, 0.07f, 0.06f}, 0.05f, {0.200f, 0.025f, 0.010f}},  // 9 metal
    {{0.13f, 0.20f, 0.24f}, 0.05f, {0.015f, 0.002f, 0.001f}},  // 10 rock
};
#define TA_NMATERIALS ((int)(sizeof materials / sizeof materials[0]))

static int material_of(const char *name)
{
    static const struct { const char *word; int mat; } words[] = {
        {"carpet", 5}, {"fabric", 5}, {"drape", 5}, {"cloth", 5}, {"curtain", 5}, {"vinyl", 5},
        {"cushion", 5}, {"couch", 5}, {"bed", 5}, {"glass", 6}, {"window", 6}, {"mirror", 6},
        {"tile", 3}, {"marble", 3}, {"ceramic", 3}, {"porcelain", 3}, {"brick", 1},
        {"concrete", 2}, {"cement", 2}, {"asphalt", 2}, {"street", 2}, {"sidewalk", 2},
        {"stone", 10}, {"rock", 10}, {"cliff", 10}, {"gravel", 4}, {"dirt", 4}, {"sand", 4},
        {"grass", 4}, {"plaster", 7}, {"drywall", 7}, {"ceiling", 7}, {"wood", 8}, {"plank", 8},
        {"metal", 9}, {"steel", 9}, {"grate", 9}, {"elev", 9}, {"pipe", 9}, {"vent", 9},
    };
    char low[128];
    size_t i = 0;
    for (; name[i] && i < sizeof low - 1; i++) low[i] = (char)(name[i] >= 'A' && name[i] <= 'Z' ? name[i] + 32 : name[i]);
    low[i] = 0;
    for (size_t k = 0; k < sizeof words / sizeof words[0]; k++)
        if (strstr(low, words[k].word)) return words[k].mat;
    return 0;
}

// --- the map ----------------------------------------------------------------------

// From bl_bsp.c with each map the game opens: its surfaces as a triangle mesh, handed to
// the simulation thread. The world is freed after this returns, so everything is copied.
void bl_audio_note_map(const struct bl_bsp_world *w, const char *host_path)
{
    (void)host_path;
    int cap_v = 0, cap_t = 0;
    for (int f = 0; f < w->nfaces; f++) {
        const struct bl_bsp_face *fc = &w->faces[f];
        if (fc->dside > 1) cap_v += fc->dside * fc->dside, cap_t += 2 * (fc->dside - 1) * (fc->dside - 1);
        else if (fc->count >= 3) cap_v += fc->count, cap_t += fc->count - 2;
    }
    IPLVector3 *v = malloc(sizeof *v * (cap_v ? cap_v : 1));
    IPLTriangle *t = malloc(sizeof *t * (cap_t ? cap_t : 1));
    IPLint32 *m = malloc(sizeof *m * (cap_t ? cap_t : 1));
    int nv = 0, nt = 0, skipped = 0, per_mat[TA_NMATERIALS] = {0};
    for (int f = 0; f < w->nfaces; f++) {
        const struct bl_bsp_face *fc = &w->faces[f];
        const struct bl_bsp_texinfo *ti = fc->texinfo >= 0 && fc->texinfo < w->ntexinfo ? &w->texinfo[fc->texinfo] : NULL;
        const struct bl_bsp_texdata *td = ti && ti->texdata >= 0 && ti->texdata < w->ntexdata ? &w->texdata[ti->texdata] : NULL;
        const char *name = td ? td->name : "";
        // Sky lets the sound out; tool brushes (triggers, clips) and see-through faces
        // (fences, grilles) do not stop it; nodraw faces sit inside walls.
        int glass = strcasestr(name, "glass") != NULL;
        if ((ti && (ti->flags & (0x4 | 0x80))) || !strncasecmp(name, "tools/", 6) || (td && td->see_through && !glass)) {
            skipped++;
            continue;
        }
        int mat = material_of(name);
        if (fc->dside > 1) {
            int s = fc->dside, base = nv;
            for (int i = 0; i < s * s; i++) v[nv++] = to_ipl(w->dverts[fc->dfirst + i].pos, TA_METRES);
            for (int r = 0; r + 1 < s; r++)
                for (int c = 0; c + 1 < s; c++) {
                    int a = base + r * s + c, b = a + 1, d = a + s, e = d + 1;
                    t[nt] = (IPLTriangle){{a, d, b}}, m[nt++] = mat;
                    t[nt] = (IPLTriangle){{b, d, e}}, m[nt++] = mat;
                    per_mat[mat] += 2;
                }
            continue;
        }
        if (fc->count < 3) continue;
        int base = nv;
        for (int i = 0; i < fc->count; i++) {
            const float *p = w->verts[w->index[fc->first + i]];
            float q[3] = {p[0] + fc->origin[0], p[1] + fc->origin[1], p[2] + fc->origin[2]};
            v[nv++] = to_ipl(q, TA_METRES);
        }
        for (int i = 1; i + 1 < fc->count; i++) t[nt] = (IPLTriangle){{base, base + i, base + i + 1}}, m[nt++] = mat, per_mat[mat]++;
    }
    fprintf(stderr,
            "[audio] traced echo: %s: %d triangles (%d faces left out: sky, tools, see-through); "
            "materials: generic %d, brick %d, concrete %d, tile %d, gravel %d, carpet %d, glass %d, plaster %d, "
            "wood %d, metal %d, rock %d\n",
            w->name, nt, skipped, per_mat[0], per_mat[1], per_mat[2], per_mat[3], per_mat[4], per_mat[5],
            per_mat[6], per_mat[7], per_mat[8], per_mat[9], per_mat[10]);
    pthread_mutex_lock(&lock);
    free(new_verts), free(new_tris), free(new_mats);
    new_verts = v, new_tris = t, new_mats = m, new_nverts = nv, new_ntris = nt, new_count++;
    snprintf(new_name, sizeof new_name, "%s", w->name);
    listener_known = 0;  // the camera's place in the last map is not one in this map
    pthread_cond_signal(&wake);
    pthread_mutex_unlock(&lock);
}

// From metal_render.m once a frame: the world camera's place and its view rows (x, y
// and w rows of its view-projection; their first three parts point right, up and ahead).
void bl_audio_note_listener(const float pos[3], const float m[4][4])
{
    float axis[3][3];
    const int rows[3] = {0, 1, 3};
    for (int i = 0; i < 3; i++) {
        const float *r = m[rows[i]];
        float l = sqrtf(r[0] * r[0] + r[1] * r[1] + r[2] * r[2]);
        if (l <= 0) return;
        for (int k = 0; k < 3; k++) axis[i][k] = r[k] / l;
    }
    pthread_mutex_lock(&lock);
    listener.right = to_ipl(axis[0], 1), listener.up = to_ipl(axis[1], 1), listener.ahead = to_ipl(axis[2], 1);
    listener.origin = to_ipl(pos, TA_METRES);
    if (!listener_known) pthread_cond_signal(&wake);
    listener_known = 1;
    pthread_mutex_unlock(&lock);
}

// --- simulation -------------------------------------------------------------------

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

// Sleeps for a time, or until the game exits.
static void rest_a_while(double seconds)
{
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    long ns = until.tv_nsec + (long)(seconds * 1e9);
    until.tv_sec += ns / 1000000000L, until.tv_nsec = ns % 1000000000L;
    pthread_mutex_lock(&lock);
    while (!stopping && pthread_cond_timedwait(&wake, &lock, &until) == 0) {}
    pthread_mutex_unlock(&lock);
}

static int make(void)
{
    IPLContextSettings cs = {.version = STEAMAUDIO_VERSION, .simdLevel = IPL_SIMDLEVEL_NEON};
    IPLAudioSettings as = {TA_RATE, TA_FRAME};
    IPLHRTFSettings hs = {.type = IPL_HRTFTYPE_DEFAULT, .volume = 1.0f};
    IPLSimulationSettings ss = {
        .flags = IPL_SIMULATIONFLAGS_REFLECTIONS,
        .sceneType = IPL_SCENETYPE_DEFAULT,
        .reflectionType = IPL_REFLECTIONEFFECTTYPE_CONVOLUTION,
        .maxNumRays = TA_RAYS,
        .numDiffuseSamples = 32,
        .maxDuration = TA_SECONDS,
        .maxOrder = TA_ORDER,
        .maxNumSources = 1,
        .numThreads = 2,
        .samplingRate = TA_RATE,
        .frameSize = TA_FRAME,
    };
    IPLSourceSettings src = {IPL_SIMULATIONFLAGS_REFLECTIONS};
    IPLReflectionEffectSettings rs = {IPL_REFLECTIONEFFECTTYPE_CONVOLUTION, (IPLint32)(TA_SECONDS * TA_RATE), TA_CHANNELS};
    IPLerror e;
    if ((e = p_iplContextCreate(&cs, &ctx)) || (e = p_iplHRTFCreate(ctx, &as, &hs, &hrtf)) ||
        (e = p_iplSimulatorCreate(ctx, &ss, &sim)) || (e = p_iplSourceCreate(sim, &src, &source)) ||
        (e = p_iplReflectionEffectCreate(ctx, &as, &rs, &reflect))) {
        fprintf(stderr, "[audio] traced echo: Steam Audio setup failed (error %d)\n", (int)e);
        return 0;
    }
    IPLAmbisonicsDecodeEffectSettings ds = {{IPL_SPEAKERLAYOUTTYPE_STEREO, 0, NULL}, hrtf, TA_ORDER};
    if ((e = p_iplAmbisonicsDecodeEffectCreate(ctx, &as, &ds, &decode))) {
        fprintf(stderr, "[audio] traced echo: Steam Audio decoder failed (error %d)\n", (int)e);
        return 0;
    }
    p_iplSourceAdd(source, sim);
    p_iplSimulatorCommit(sim);
    return 1;
}

static void *simulate(void *arg)
{
    (void)arg;
    // The echo has taken the place of the engine's room effect, so it cannot be left out.
    if (!load_library()) bl_fatal("the room echo needs third_party/steamaudio/libphonon.dylib (it comes with the source)");
    if (!make()) bl_fatal("Steam Audio could not be set up for the room echo");
    atomic_store(&ready, 1);
    fprintf(stderr, "[audio] traced echo: Steam Audio ready (%d rays, %d bounces, %.1f s of echo)\n", TA_RAYS,
            TA_BOUNCES, TA_SECONDS);
    IPLScene scene = NULL;
    IPLStaticMesh mesh = NULL;
    int have = 0, runs = 0, scene_ok = 0, fresh = 0;
    double spent = 0;
    IPLCoordinateSpace3 last = {0};
    for (;;) {
        pthread_mutex_lock(&lock);
        while (!stopping && !(new_count != have || (scene_ok && listener_known))) pthread_cond_wait(&wake, &lock);
        if (stopping) {
            pthread_mutex_unlock(&lock);
            return NULL;
        }
        IPLVector3 *v = NULL;
        IPLTriangle *t = NULL;
        IPLint32 *mt = NULL;
        int nv = 0, nt = 0;
        char name[128];
        if (new_count != have) {
            v = new_verts, t = new_tris, mt = new_mats, nv = new_nverts, nt = new_ntris;
            new_verts = NULL, new_tris = NULL, new_mats = NULL;
            have = new_count;
            snprintf(name, sizeof name, "%s", new_name);
        }
        IPLCoordinateSpace3 at = listener;
        pthread_mutex_unlock(&lock);
        if (v) {
            // A new map: its scene replaces the last. One Steam Audio did not take (or with
            // no surfaces) has no echo: the last map's is not traced in its place.
            atomic_store(&traced, 0);
            scene_ok = 0;
            IPLScene ns = NULL;
            IPLStaticMesh nm = NULL;
            IPLSceneSettings sc = {.type = IPL_SCENETYPE_DEFAULT};
            IPLStaticMeshSettings ms = {nv, nt, TA_NMATERIALS, v, t, mt, (IPLMaterial *)materials};
            double t0 = now();
            if (nt && !p_iplSceneCreate(ctx, &sc, &ns) && !p_iplStaticMeshCreate(ns, &ms, &nm)) {
                p_iplStaticMeshAdd(nm, ns);
                p_iplSceneCommit(ns);
                p_iplSimulatorSetScene(sim, ns);
                p_iplSimulatorCommit(sim);
                if (mesh) p_iplStaticMeshRelease(&mesh);
                if (scene) p_iplSceneRelease(&scene);
                scene = ns, mesh = nm, scene_ok = 1, fresh = 1;
                fprintf(stderr, "[audio] traced echo: %s handed to Steam Audio (%.0f ms)\n", name, (now() - t0) * 1e3);
            } else {
                if (ns) p_iplSceneRelease(&ns);
                fprintf(stderr, "[audio] traced echo: %s: Steam Audio did not take its surfaces\n", name);
            }
            free(v), free(t), free(mt);
            runs = 0, spent = 0;
            continue;
        }
        // A new map is traced at once, so its echo is there for its first sound. After that
        // there is nothing to do while no sound has gone through the echo for a second, or
        // while the camera is where the last trace was made (within 4 inches and 2 degrees):
        // the same rays would give the same echo. Looked at four times a second.
        int moved = fabsf(at.origin.x - last.origin.x) + fabsf(at.origin.y - last.origin.y) +
                            fabsf(at.origin.z - last.origin.z) > 0.1f ||
                    at.ahead.x * last.ahead.x + at.ahead.y * last.ahead.y + at.ahead.z * last.ahead.z < 0.9994f;
        if (!fresh && (!moved || (int64_t)(now() * 1e3) - atomic_load(&wanted_ms) > 1000)) {
            rest_a_while(0.25);
            continue;
        }
        fresh = 0, last = at;
        // The echo where the camera is: a source at the listener, the reflections traced
        // from it back to the listener.
        IPLSimulationSharedInputs shared = {
            .listener = at, .numRays = TA_RAYS, .numBounces = TA_BOUNCES, .duration = TA_SECONDS,
            .order = TA_ORDER, .irradianceMinDistance = 1.0f,
        };
        IPLSimulationInputs in = {
            .flags = IPL_SIMULATIONFLAGS_REFLECTIONS, .source = at,
            .reverbScale = {1.0f, 1.0f, 1.0f},
        };
        double t0 = now();
        p_iplSimulatorSetSharedInputs(sim, IPL_SIMULATIONFLAGS_REFLECTIONS, &shared);
        p_iplSourceSetInputs(source, IPL_SIMULATIONFLAGS_REFLECTIONS, &in);
        p_iplSimulatorRunReflections(sim);
        double dt = now() - t0;
        atomic_store(&traced, 1);
        spent += dt;
        if (++runs == 1)
            fprintf(stderr, "[audio] traced echo: first trace, at %.1f %.1f %.1f m (%.0f ms)\n", at.origin.x,
                    at.origin.y, at.origin.z, dt * 1e3);
        if (runs == 20)
            fprintf(stderr, "[audio] traced echo: traced at %.1f %.1f %.1f m, %.0f ms a trace\n", at.origin.x,
                    at.origin.y, at.origin.z, spent / runs * 1e3);
        if (runs % 600 == 0) spent = 0, runs = 20;
        // Four times a second: the room round the camera changes slowly.
        if (0.25 - dt > 0) rest_a_while(0.25 - dt);
    }
    return NULL;
}

// At exit the thread is stopped and waited for, so the library is not unloaded under a
// trace. Not from the thread itself (a fatal error there).
static pthread_t sim_thread;

static void stop_thread(void)
{
    if (pthread_equal(pthread_self(), sim_thread)) return;
    pthread_mutex_lock(&lock);
    stopping = 1;
    pthread_cond_signal(&wake);
    pthread_mutex_unlock(&lock);
    pthread_join(sim_thread, NULL);
}

static void start_thread(void)
{
    if (!pthread_create(&sim_thread, NULL, simulate, NULL)) atexit(stop_thread);
}

static void start(void)
{
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, start_thread);
}

// --- the room buffer ---------------------------------------------------------------

// The room buffer's samples (count of them, int left and right, the mixer's 16-bit scale)
// mixed down to one channel and run through the traced echo a block at a time; the echo
// comes out one block (TA_FRAME) later and is added in. Until a map is traced the buffer
// is left as it is.
static void room_echo(int32_t *pb, int count)
{
    start();
    atomic_store(&wanted_ms, (int64_t)(now() * 1e3));
    static float in_block[TA_FRAME], amb[TA_CHANNELS][TA_FRAME], wet[2][TA_FRAME];
    static float wet_out[2][TA_FRAME];
    static int filled, playing_out = TA_FRAME;
    static float *amb_ptr[TA_CHANNELS], *wet_ptr[2];
    static float *in_ptr[1] = {in_block};
    if (!amb_ptr[0]) {
        for (int c = 0; c < TA_CHANNELS; c++) amb_ptr[c] = amb[c];
        wet_ptr[0] = wet[0], wet_ptr[1] = wet[1];
    }
    const float to_float = 1.0f / 32768.0f;
    for (int i = 0; i < count; i++) {
        in_block[filled] = 0.5f * (pb[2 * i] + pb[2 * i + 1]) * to_float;
        if (playing_out < TA_FRAME) {
            pb[2 * i] += (int32_t)lrintf(wet_out[0][playing_out] * 32768.0f);
            pb[2 * i + 1] += (int32_t)lrintf(wet_out[1][playing_out] * 32768.0f);
        }
        playing_out++;
        if (++filled < TA_FRAME) continue;
        filled = 0, playing_out = 0;
        if (!atomic_load(&ready) || !atomic_load(&traced)) {
            memset(wet_out, 0, sizeof wet_out);
            continue;
        }
        IPLSimulationOutputs o;
        memset(&o, 0, sizeof o);
        p_iplSourceGetOutputs(source, IPL_SIMULATIONFLAGS_REFLECTIONS, &o);
        IPLReflectionEffectParams rp = o.reflections;
        rp.type = IPL_REFLECTIONEFFECTTYPE_CONVOLUTION;
        rp.numChannels = TA_CHANNELS;
        rp.irSize = (IPLint32)(TA_SECONDS * TA_RATE);
        IPLAudioBuffer ib = {1, TA_FRAME, in_ptr}, ab = {TA_CHANNELS, TA_FRAME, amb_ptr}, wb = {2, TA_FRAME, wet_ptr};
        p_iplReflectionEffectApply(reflect, &rp, &ib, &ab, NULL);
        pthread_mutex_lock(&lock);
        IPLCoordinateSpace3 at = listener;
        pthread_mutex_unlock(&lock);
        IPLAmbisonicsDecodeEffectParams dp = {TA_ORDER, hrtf, at, IPL_FALSE};
        p_iplAmbisonicsDecodeEffectApply(decode, &dp, &ab, &wb);
        for (int c = 0; c < 2; c++)
            for (int k = 0; k < TA_FRAME; k++) wet_out[c][k] = wet[c][k] * TA_WET;
    }
}

extern char engine_DspProcessOrig[];

static uint32_t u32_at(uint32_t guest) { return *(const uint32_t *)bl_g2h(guest); }

static uint32_t pop(_cpu *cpu)
{
    uint32_t v = *(const uint32_t *)REG2PTR(esp);
    esp += 4;
    return v;
}

// Engine 0x2012F310, DSP_Process(idsp, front, rear, count), cdecl: one of the engine's
// sound effects on a buffer of samples. The hook pushes the label of the room effect's
// handle (0x21315EE4) and of dsp_on's ConVar (0x2132ADF4: its value at +0x2c). The room
// effect, while dsp_on is set, is the traced echo; the rest go to the original.
void bl_engine_DspProcess(_cpu *cpu)
{
    uint32_t dsp_on = pop(cpu), room = pop(cpu);
    const uint32_t *a = (const uint32_t *)REG2PTR(esp + 4);
    uint32_t args[4] = {a[0], a[1], a[2], a[3]};
    uint32_t var = u32_at(dsp_on);
    if (args[0] == u32_at(room) && var && u32_at(var + 0x2c)) {
        if (args[1] && (int32_t)args[3] > 0) room_echo((int32_t *)bl_g2h(args[1]), (int32_t)args[3]);
        return;
    }
    bl_call_guest(cpu, bl_h2g(engine_DspProcessOrig), BL_CDECL, 0, 4, args);
}
