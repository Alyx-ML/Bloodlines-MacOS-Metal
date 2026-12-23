// --- hair physics (tinyNeDO) -----------------------------------------------------------
//
// Strand hair (hair_run) swings: some of its strands, spread over the hair (guides,
// HSIM_GUIDES at most), are simulated as elastic rods by tinyNeDO's neural optimiser
// (third_party/nedo, its Metal shaders and 22.5 KB of weights, copied to build/tinynedo by
// link_boot.sh): each frame the guides' points as the game animated them are the targets,
// the root and the points on the scalp follow them exactly (pinned), the rest are pulled
// towards them by a spring that is strong near the scalp and weak far from it (the
// pigtails), and inertia, stretch and bending (towards the pose's own curves) do the rest.
// No gravity: the modelled hair already hangs, so with it the free ends would sag below
// the pose; they swing about it as the head moves instead. Every strand then moves
// by its three nearest guides' offsets from their targets, at the same share of its length.
// Within the frame's command buffer (no waiting), between the strands' capture and
// hair_seg. BL_HAIR_SIM=0 turns it off (the strands as animated).
//
// The strands' captured points are clip positions (the game's own vertex shader, with the
// renderer's half pixel and the TAA offset added). hsim_run takes the frame's world camera
// (taa_world_cam, as the motion vectors: a character's own c8 to c11 may hold something
// else, which put the simulation in a warped space and threw the hair about) with the
// draw's offset added (hair_capture), and its inverse, so the points go to world space
// (inches, z up), into the simulation's (metres, y up), and back. A frame without a world
// camera leaves the hair as animated and starts the simulation over on the next.

#define HSIM_GUIDES 512
#define HSIM_SUBSTEPS 1
#define HSIM_ITERS 6
#define HSIM_NEAR 0.4f   // inches from the scalp: followed fully (pinned below HSIM_PIN)
#define HSIM_FREE 2.0f   // and from here on: the weak spring alone
#define HSIM_PIN 0.3f
// What the strands are moved by: the guides' offsets from the pose, each frame an eighth of
// the way to the new one. The solver (6 iterations a frame) leaves its answer a little off,
// differently each frame: with a talking head's nods the drawn strands jumped up to half an
// inch frame to frame, which boiled; smoothed, under a tenth. One step a frame, calmer than
// two. The loose ends swing about 3 in with a turning head, 4.5 after a sudden turn, settling
// in a second; still, they stay put (tests/hair_sim_test.m).
#define HSIM_SMOOTH 0.12f
// The weak spring back to the pose, past HSIM_FREE (per unit mass; 3600 at the scalp).
#define HSIM_FOLLOW 150.0f
// Jeanette's own fringe (the game's triangles, beside the strands) sways a little: one soft
// spring for the whole fringe (HSWAY_HZ swings a second, damped to almost none after two)
// round where the game puts it, pushed by the change of speed of the scalp's middle,
// smoothed (HSWAY_SMOOTH of the way each frame) so uneven frame times do not shake it.
// Steady walking leaves it in place. Each vertex takes its share of the swing (metal_render.m
// sway weights: the tips all of it, the roots none), at most HSWAY_MAX inches.
#define HSWAY_HZ 2.2f
#define HSWAY_DAMP 0.35f
#define HSWAY_SMOOTH 0.15f
#define HSWAY_MAX 0.6f

struct hsim {
    uint32_t nodes, npts, nsegs, nbends, nclusters, nparts, nguides;
    id<MTLBuffer> src, info, segs, seg_meta, bends, bend_meta, csr_row, csr_nbr, cluster_id, cluster_inv, coarse_row,
        coarse_nbr, pw, sm, groot, mean;
    id<MTLBuffer> tgt, prev, pin, pos, vel, inertial, candidate, pred_disp, grad, raw_grad, last_grad, last_update,
        log_scale, update_out, reduce_stats, h0, v, dir, pool_acc, coarse_acc, coarse_h, coarse_out, frac, flag;
    double last_t;
    unsigned long last_frame;
    int rest_done;  // the rods' rest lengths taken (hs_rest)
};

// tinyNeDO's uniform blocks, laid out as its tiny_nedo_v2.metal has them.
struct hsim_sim_params {
    uint32_t num_verts, num_faces, num_hinges, num_edges;
    float dt, gravity, damping, mu;
    float bulk, stretch_slope, contact_r, contact_k;
    float friction, friction_eps, query_radius, curv_thresh;
    float pull_target[4];
    uint32_t pull_vertex, max_vt_pairs;
    float rest_excl_r2;
    uint32_t hash_table_mask;
    float sphere_pos[4], sphere_vel[4], box_pos[4], box_half[4], box_rot0[4], box_rot1[4], box_rot2[4];
    uint32_t ee_params[4];
    float wind_vec[4], aniso_params[4];
};
struct hsim_dat_params {
    uint32_t num_verts, num_faces;
    float dt, gamma, safe_radius, sphere_r, floor_y;
    uint32_t num_capsules;
    float sphere_pos[4], box_pos[4], box_half[4], box_rot0[4], box_rot1[4], box_rot2[4];
};
struct hsim_capsules {
    uint32_t count, pad[3];
    float caps[32][12];
};
struct hsim_nedo { uint32_t num_verts, num_reduce_parts, num_clusters, pad; };
// Ours (HSP below).
struct hsim_frame {
    float inv[4][4], fwd[4][4];
    uint32_t nodes, npts, nsegs, nbends;
    float alpha, force, pad[2];
};
// Each strand point's three guides: their points at its share of the length (lo and lo + 1,
// frac between), and how much each counts.
struct hsim_weights { uint32_t lo[4]; float frac[4], w[4]; };

static const char hsim_source[] =
    "\n// --- the game's hair (metal_render.m hair_sim.inc) ---\n"
    "struct HSP { float4 inv[4]; float4 fwd[4]; uint nodes, npts, nsegs, nbends; float alpha, force, p0, p1; };\n"
    "struct HSW { uint4 lo; float4 frac; float4 w; };\n"
    "static inline float3 hs_world(constant HSP &h, float4 c) {\n"
    "    float4 w = float4(dot(h.inv[0], c), dot(h.inv[1], c), dot(h.inv[2], c), dot(h.inv[3], c));\n"
    "    return w.xyz / w.w; }\n"
    // Source's inches with z up to metres with y up, and back.
    "static inline float3 hs_to_sim(float3 p) { return float3(p.x, p.z, -p.y) * 0.0254f; }\n"
    "static inline float3 hs_from_sim(float3 s) { return float3(s.x, -s.z, s.y) * (1.0f / 0.0254f); }\n"
    // The guides' points as animated this frame (a point that is not finite keeps the last).
    "kernel void hs_target(constant HSP &h [[buffer(0)]], device const float4 *cap [[buffer(1)]],\n"
    "                      device const uint *src [[buffer(2)]], device float4 *tgt [[buffer(3)]],\n"
    "                      device atomic_uint *flag [[buffer(4)]], device const float4 *prev [[buffer(5)]],\n"
    "                      uint i [[thread_position_in_grid]]) {\n"
    "    if (i == 0u) atomic_store_explicit(flag, 0u, memory_order_relaxed);\n"
    "    if (i >= h.nodes) return;\n"
    "    float3 p = hs_to_sim(hs_world(h, cap[src[i] * 2u]));\n"
    "    tgt[i] = float4(all(isfinite(p)) ? p : prev[i].xyz, 0.0f); }\n"
    // A pinned point that jumped more than 30 cm since the last frame: the character was
    // moved (a cut, a teleport), so the simulation starts over from the pose.
    "kernel void hs_detect(constant HSP &h [[buffer(0)]], device const float4 *tgt [[buffer(1)]],\n"
    "                      device const float4 *prev [[buffer(2)]], device const float4 *info [[buffer(3)]],\n"
    "                      device atomic_uint *flag [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= h.nodes || info[i].z < 0.5f) return;\n"
    "    if (distance(tgt[i].xyz, prev[i].xyz) > 0.3f) atomic_store_explicit(flag, 1u, memory_order_relaxed); }\n"
    "kernel void hs_reset(constant HSP &h [[buffer(0)]], device const float4 *tgt [[buffer(1)]],\n"
    "                     device float4 *prev [[buffer(2)]], device float4 *pos [[buffer(3)]], device float4 *vel [[buffer(4)]],\n"
    "                     device float4 *last_grad [[buffer(5)]], device float4 *last_update [[buffer(6)]],\n"
    "                     device float4 *log_scale [[buffer(7)]], device atomic_uint *flag [[buffer(8)]],\n"
    "                     device const float4 *info [[buffer(9)]], device float4 *sm [[buffer(10)]],\n"
    "                     uint i [[thread_position_in_grid]]) {\n"
    "    if (h.force < 0.5f && atomic_load_explicit(flag, memory_order_relaxed) == 0u) return;\n"
    "    if (i == 0u) { float l = log(1.0e-4f); log_scale[0] = log_scale[1] = float4(l, l, l, 0.0f); }\n"
    "    if (i >= h.nodes) return;\n"
    "    float3 t = tgt[i].xyz;\n"
    "    pos[i] = float4(t, info[i].x); vel[i] = float4(0.0f, 0.0f, 0.0f, info[i].z); prev[i] = float4(t, 0.0f);\n"
    "    last_grad[i] = 0.0f; last_update[i] = 0.0f; sm[i] = 0.0f; }\n"
    // The loose points carried along by how far the scalp as a whole moved since the last
    // frame (the pinned points' mean): walking does not leave the ends behind, while a turn or
    // a nod (each root moving its own way) is left to the solver, so the hair swings with it.
    "kernel void hs_mean(constant HSP &h [[buffer(0)]], device const float4 *tgt [[buffer(1)]],\n"
    "                    device const float4 *prev [[buffer(2)]], device const float4 *info [[buffer(3)]],\n"
    "                    device float4 *mean [[buffer(4)]], uint t [[thread_position_in_threadgroup]]) {\n"
    "    threadgroup float4 acc[256], at[256];\n"
    "    float4 a = 0.0f, b = 0.0f;\n"
    "    for (uint i = t; i < h.nodes; i += 256u)\n"
    "        if (info[i].z > 0.5f) a += float4(tgt[i].xyz - prev[i].xyz, 1.0f), b += float4(tgt[i].xyz, 1.0f);\n"
    "    acc[t] = a, at[t] = b;\n"
    "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "    for (uint s = 128u; s > 0u; s >>= 1) {\n"
    "        if (t < s) acc[t] += acc[t + s], at[t] += at[t + s];\n"
    "        threadgroup_barrier(mem_flags::mem_threadgroup); }\n"
    // mean[1]: where the scalp is (its pinned points' middle), for the fringe's sway
    "    if (t == 0u) mean[0] = acc[0].w > 0.0f ? float4(acc[0].xyz / acc[0].w, 0.0f) : 0.0f,\n"
    "                 mean[1] = at[0].w > 0.0f ? float4(at[0].xyz / at[0].w, 1.0f) : 0.0f; }\n"
    // The fringe's sway (HSWAY_*), one thread: the spring (st: offset, its speed, the smoothed
    // speed of the scalp's middle, that middle; and the offset as drawn, for tests) round the
    // scalp's middle (mean[1]), and the clip-space step of the whole swing (out[0]) that the
    // sway variant adds to each vertex times its weight, for the next frame's draw.
    // p0: the step's seconds; p1: the soft limit.
    "kernel void hs_sway(constant HSP &h [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
    "                    device float4 *s [[buffer(3)]], device const float4 *mean [[buffer(4)]]) {\n"
    "    if (!(mean[1].w > 0.5f)) { out[0] = 0.0f; s[3].w = 0.0f; return; }\n"
    "    float3 t = hs_from_sim(mean[1].xyz);\n"
    "    float dt = h.p0, om = 6.2831853f * float(HSWAY_HZ), k = om * om, cd = 2.0f * float(HSWAY_DAMP) * om;\n"
    "    float3 r = s[0].xyz, u = s[1].xyz, vs = s[2].xyz;\n"
    "    if (h.force > 0.5f || s[3].w < 0.5f || distance(t, s[3].xyz) > 12.0f) r = 0.0f, u = 0.0f, vs = 0.0f;\n"
    "    else {\n"
    "        float3 vn = mix(vs, (t - s[3].xyz) / dt, float(HSWAY_SMOOTH));\n"
    "        u += (-k * r - cd * u) * dt - (vn - vs);\n"
    "        r += u * dt;\n"
    "        vs = vn;\n"
    "        float l = length(r);\n"
    "        if (l > 2.0f * h.p1) r *= 2.0f * h.p1 / l, u *= 0.5f;\n"
    "    }\n"
    "    float l2 = dot(r, r);\n"
    "    if (!(l2 < 1.0e4f)) r = 0.0f, u = 0.0f, vs = 0.0f, l2 = 0.0f;\n"
    "    s[0] = float4(r, 0.0f), s[1] = float4(u, 0.0f), s[2] = float4(vs, 0.0f), s[3] = float4(t, 1.0f);\n"
    "    float3 o = r * rsqrt(1.0f + l2 / (h.p1 * h.p1));\n"
    "    s[4] = float4(o, 0.0f);\n"
    "    float4 q = float4(o, 0.0f);\n"
    "    out[0] = float4(dot(h.fwd[0], q), dot(h.fwd[1], q), dot(h.fwd[2], q), dot(h.fwd[3], q)); }\n"
    "kernel void hs_shift(constant HSP &h [[buffer(0)]], device const float4 *info [[buffer(3)]],\n"
    "                     device float4 *pos [[buffer(4)]], device const float4 *mean [[buffer(5)]],\n"
    "                     uint i [[thread_position_in_grid]]) {\n"
    "    if (h.force > 0.5f || i >= h.nodes || info[i].z > 0.5f) return;\n"
    "    pos[i].xyz += mean[0].xyz; }\n"
    // The rods' rest lengths: the pose's, the first frame. Bending's strength scaled by the
    // two segments' lengths to tinyNeDO's hair (2.7 cm): its stiffness goes as one over their
    // product, and Jeanette's average 1.2 cm, some 1 mm, which the solver was not trained
    // for (the strands stretched 30 times over and flew about; an offline test of her
    // strands, a still head and turning ones, settles within a second this way).
    "kernel void hs_rest(constant HSP &h [[buffer(0)]], device const float4 *tgt [[buffer(1)]],\n"
    "                    device const uint2 *segs [[buffer(2)]], device float4 *seg_meta [[buffer(3)]],\n"
    "                    device const uint4 *bends [[buffer(4)]], device float4 *bend_meta [[buffer(5)]],\n"
    "                    uint i [[thread_position_in_grid]]) {\n"
    "    if (i < h.nsegs) { uint2 s = segs[i]; seg_meta[i].x = max(distance(tgt[s.x].xyz, tgt[s.y].xyz), 1.0e-4f); }\n"
    "    if (i < h.nbends) {\n"
    "        uint4 b = bends[i];\n"
    "        bend_meta[i].y = max(distance(tgt[b.x].xyz, tgt[b.y].xyz), 1.0e-4f);\n"
    "        bend_meta[i].z = max(distance(tgt[b.y].xyz, tgt[b.z].xyz), 1.0e-4f);\n"
    "        bend_meta[i].x *= bend_meta[i].y * bend_meta[i].z * (1.0f / (0.027f * 0.027f));\n"
    "    } }\n"
    // A substep's targets, between the last frame's and this one's: where pinned points go
    // and the others are pulled to (w: pinned).
    "kernel void hs_pins(constant HSP &h [[buffer(0)]], device const float4 *tgt [[buffer(1)]],\n"
    "                    device const float4 *prev [[buffer(2)]], device const float4 *info [[buffer(3)]],\n"
    "                    device float4 *pin [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= h.nodes) return;\n"
    "    pin[i] = float4(mix(prev[i].xyz, tgt[i].xyz, h.alpha), info[i].z); }\n"
    // The rods' gradient on top of tinyNeDO's (inertia, vertex_grad_sdf): axial stretch and
    // discrete curvature bending, as its rod_grad.wgsl, the bending measured from the pose's
    // curvature (the substep's targets, so it turns with the head), and the pull towards
    // the pose (info.y, N/m).
    "kernel void hs_rod_grad(constant HSP &h [[buffer(0)]], device const uint2 *segs [[buffer(1)]],\n"
    "                        device const float4 *seg_meta [[buffer(2)]], device const uint4 *bends [[buffer(3)]],\n"
    "                        device const float4 *bend_meta [[buffer(4)]], device const float4 *candidate [[buffer(5)]],\n"
    "                        device atomic_uint *grad [[buffer(6)]], device const float4 *pin [[buffer(7)]],\n"
    "                        device const float4 *info [[buffer(8)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i < h.nsegs) {\n"
    "        uint2 s = segs[i]; float4 m = seg_meta[i];\n"
    "        float3 e = candidate[s.y].xyz - candidate[s.x].xyz; float len = length(e);\n"
    "        if (len > 1.0e-7f) {\n"
    "            float3 f = m.y * (len - m.x) * (e / len);\n"
    "            add_grad_vec3(grad, s.x, -f); add_grad_vec3(grad, s.y, f);\n"
    "        }\n"
    "    }\n"
    "    if (i < h.nbends) {\n"
    "        uint4 b = bends[i]; float4 m = bend_meta[i];\n"
    "        float3 x0 = candidate[b.x].xyz, x1 = candidate[b.y].xyz, x2 = candidate[b.z].xyz;\n"
    "        float i0 = 1.0f / max(m.y, 1.0e-5f), i1 = 1.0f / max(m.z, 1.0e-5f);\n"
    "        float3 k = (x2 - x1) * i1 - (x1 - x0) * i0 - ((pin[b.z].xyz - pin[b.y].xyz) * i1 - (pin[b.y].xyz - pin[b.x].xyz) * i0);\n"
    "        float3 g0 = (m.x * i0) * k, g2 = (m.x * i1) * k;\n"
    "        add_grad_vec3(grad, b.x, g0); add_grad_vec3(grad, b.y, -g0 - g2); add_grad_vec3(grad, b.z, g2);\n"
    "    }\n"
    "    if (i < h.nodes && info[i].z < 0.5f) add_grad_vec3(grad, i, info[i].y * (candidate[i].xyz - pin[i].xyz));\n"
    "}\n"
    // The guides' offsets from the pose, smoothed (HSIM_SMOOTH, h.p0), then the targets kept
    // for the next frame.
    // Each guide walked from its root with every rod put back to its rest length (pinned points
    // stay), and the velocity told of the move: a quick swing never stretches the hair.
    "kernel void hs_len(constant HSP &h [[buffer(0)]], device const uint2 *groot [[buffer(1)]],\n"
    "                   device float4 *pos [[buffer(2)]], device float4 *vel [[buffer(3)]],\n"
    "                   device const float4 *seg_meta [[buffer(4)]], device const float4 *info [[buffer(5)]],\n"
    "                   uint g [[thread_position_in_grid]]) {\n"
    "    if (g >= h.npts) return;\n"
    "    uint b = groot[g].x, n = groot[g].y;\n"
    "    float3 at = pos[b].xyz;\n"
    "    for (uint k = 1u; k < n; k++) {\n"
    "        uint v = b + k;\n"
    "        float3 p = pos[v].xyz;\n"
    "        if (info[v].z < 0.5f) {\n"
    "            float3 d = p - at; float l = length(d), r = seg_meta[v - g - 1u].x;\n"
    "            if (l > 1.0e-6f) {\n"
    "                float3 q = at + d * (r / l);\n"
    "                vel[v].xyz += (q - p) * h.p1;\n"
    "                pos[v].xyz = q, p = q;\n"
    "            }\n"
    "        }\n"
    "        at = p;\n"
    "    }\n"
    "}\n"
    "kernel void hs_keep(constant HSP &h [[buffer(0)]], device const float4 *tgt [[buffer(1)]],\n"
    "                    device float4 *prev [[buffer(2)]], device const float4 *pos [[buffer(3)]],\n"
    "                    device float4 *sm [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= h.nodes) return;\n"
    "    sm[i] = float4(mix(sm[i].xyz, pos[i].xyz - tgt[i].xyz, h.p0), 0.0f);\n"
    "    prev[i] = tgt[i]; }\n"
    // Every strand point moved by its guides' smoothed offsets (at most 6 in),
    // back into the captured clip position.
    "kernel void hs_apply(constant HSP &h [[buffer(0)]], device float4 *cap [[buffer(1)]],\n"
    "                     device const HSW *pw [[buffer(2)]], device const float4 *sm [[buffer(3)]],\n"
    "                     uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= h.npts) return;\n"
    "    HSW w = pw[i];\n"
    "    if (w.w.x + w.w.y + w.w.z <= 0.0f) return;\n"
    "    float3 d = 0.0f;\n"
    "    for (uint k = 0u; k < 3u; k++) {\n"
    "        if (w.w[k] <= 0.0f) continue;\n"
    "        uint a = w.lo[k];\n"
    "        float3 da = sm[a].xyz, db = sm[a + 1u].xyz;\n"
    "        d += w.w[k] * mix(da, db, w.frac[k]);\n"
    "    }\n"
    "    float3 dw = hs_from_sim(d);\n"
    "    float l = length(dw);\n"
    "    if (!(l < 1.0e6f)) return;\n"
    "    if (l > 6.0f) dw *= 6.0f / l;\n"
    "    float4 c = cap[i * 2u];\n"
    "    float4 p = float4(hs_world(h, c) + dw, 1.0f);\n"
    "    float4 o = float4(dot(h.fwd[0], p), dot(h.fwd[1], p), dot(h.fwd[2], p), dot(h.fwd[3], p));\n"
    "    if (all(isfinite(o))) cap[i * 2u] = o; }\n";

// build/tinynedo, beside the game's tests folder: tinyNeDO's files (link_boot.sh).
static NSString *hsim_file(NSString *name)
{
    char exe[PATH_MAX];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) != 0) bl_fatal("hair physics: no path to the game");
    NSString *build = [[@(exe) stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    return [[build stringByAppendingPathComponent:@"tinynedo"] stringByAppendingPathComponent:name];
}

// tinyNeDO's shaders with ours after them.
static id<MTLLibrary> hsim_library(void)
{
    static id<MTLLibrary> lib;
    if (lib) return lib;
    NSString *path = hsim_file(@"tiny_nedo_v2.metal");
    NSString *src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!src)
        bl_fatal("hair physics: no %s (tools/link_boot.sh copies it from third_party/nedo; BL_HAIR_SIM=0 turns the "
                 "physics off)", path.UTF8String);
    MTLCompileOptions *o = [MTLCompileOptions new];
    o.mathMode = MTLMathModeFast;
    o.preprocessorMacros = @{@"HSWAY_HZ" : @(HSWAY_HZ), @"HSWAY_DAMP" : @(HSWAY_DAMP), @"HSWAY_SMOOTH" : @(HSWAY_SMOOTH)};
    NSError *error = nil;
    lib = [mtl newLibraryWithSource:[src stringByAppendingString:@(hsim_source)] options:o error:&error];
    if (!lib) bl_fatal("hair physics shader: %s", error.localizedDescription.UTF8String);
    return lib;
}

static id<MTLBuffer> hsim_weights_buffer(void)
{
    static id<MTLBuffer> w;
    if (w) return w;
    NSString *path = hsim_file(@"tiny_nedo_v2_w32.f16.bin");
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (d.length != 22544) bl_fatal("hair physics: %s missing or not tinyNeDO's 22.5 KB weights", path.UTF8String);
    w = [mtl newBufferWithBytes:d.bytes length:d.length options:MTLResourceStorageModeShared];
    return w;
}

// When the hair's swap goes (swaps_forget): the buffers let go, then the rest.
static void hsim_free(struct hsim *h)
{
    if (!h) return;
    h->src = h->info = h->segs = h->seg_meta = h->bends = h->bend_meta = h->csr_row = h->csr_nbr = h->cluster_id = nil;
    h->cluster_inv = h->coarse_row = h->coarse_nbr = h->pw = nil;
    h->tgt = h->prev = h->pin = h->pos = h->vel = h->inertial = h->candidate = h->pred_disp = h->grad = h->raw_grad = nil;
    h->last_grad = h->last_update = h->log_scale = h->update_out = h->reduce_stats = h->h0 = h->v = h->dir = nil;
    h->pool_acc = h->coarse_acc = h->coarse_h = h->coarse_out = h->frac = h->flag = h->sm = h->groot = h->mean = nil;
    free(h);
}

static id<MTLBuffer> hsim_buf(const void *data, size_t n, int shared)
{
    size_t room = n < 16 ? 16 : (n + 15) & ~(size_t)15;
    if (data || shared) {
        id<MTLBuffer> b = [mtl newBufferWithLength:room options:MTLResourceStorageModeShared];
        size_t given = data ? n : 0;
        if (given) memcpy(b.contents, data, given);
        memset((uint8_t *)b.contents + given, 0, room - given);
        return b;
    }
    return [mtl newBufferWithLength:room options:MTLResourceStorageModePrivate];
}

static float hsim_smooth(float a, float b, float x)
{
    float t = fminf(fmaxf((x - a) / (b - a), 0), 1);
    return t * t * (3 - 2 * t);
}

// The guides and every point's weights, from the strands as the hair file has them (rest:
// the points in the model's space, idx: the segments, two points each; scalp: the scalp's
// triangle centres in the same space).
static struct hsim *hsim_make(const float *rest, uint32_t npts, const uint32_t *idx, uint32_t nidx, const float *scalp,
                              uint32_t nscalp)
{
    // The strands: runs of points joined by segments, root first.
    int32_t *next = malloc((size_t)npts * 4);
    uint8_t *has_prev = calloc(npts, 1);
    for (uint32_t i = 0; i < npts; i++) next[i] = -1;
    for (uint32_t s = 0; s + 1 < nidx; s += 2)
        if (idx[s] < npts && idx[s + 1] < npts) next[idx[s]] = (int32_t)idx[s + 1], has_prev[idx[s + 1]] = 1;
    uint32_t ns = 0, *sstart = malloc((size_t)npts * 4), *slen = malloc((size_t)npts * 4);
    for (uint32_t i = 0; i < npts; i++) {
        if (has_prev[i] || next[i] < 0) continue;
        uint32_t n = 1;
        for (int32_t j = next[i]; j >= 0 && n < npts; j = next[j]) n++;
        if (n >= 3) sstart[ns] = i, slen[ns++] = n;
    }
    // A strand's points are consecutive in the file (make_strands.py); others are left out.
    uint32_t kept = 0;
    for (uint32_t s = 0; s < ns; s++) {
        int ok = 1;
        for (uint32_t k = 0; k + 1 < slen[s] && ok; k++) ok = next[sstart[s] + k] == (int32_t)(sstart[s] + k + 1);
        if (ok) sstart[kept] = sstart[s], slen[kept++] = slen[s];
    }
    ns = kept;
    free(next), free(has_prev);
    if (!ns) {
        free(sstart), free(slen);
        return NULL;
    }
    float(*cen)[3] = calloc(ns, 12);
    for (uint32_t s = 0; s < ns; s++) {
        for (uint32_t k = 0; k < slen[s]; k++)
            for (int c = 0; c < 3; c++) cen[s][c] += rest[(sstart[s] + k) * 3 + c] / slen[s];
    }
    // The guides: strands spread over the hair (each the farthest from those picked).
    uint32_t ng = ns < HSIM_GUIDES ? ns : HSIM_GUIDES, *guide = malloc((size_t)ng * 4);
    float *dmin = malloc((size_t)ns * 4);
    for (uint32_t s = 0; s < ns; s++) dmin[s] = 1e30f;
    uint32_t pick = 0;
    for (uint32_t g = 0; g < ng; g++) {
        guide[g] = pick;
        uint32_t far = 0;
        for (uint32_t s = 0; s < ns; s++) {
            float dx = cen[s][0] - cen[pick][0], dy = cen[s][1] - cen[pick][1], dz = cen[s][2] - cen[pick][2];
            float d = dx * dx + dy * dy + dz * dz;
            if (d < dmin[s]) dmin[s] = d;
            if (dmin[s] > dmin[far]) far = s;
        }
        pick = far;
    }
    free(dmin);
    // Their points: the simulation's nodes.
    uint32_t nodes = 0, *gbase = malloc((size_t)ng * 4);
    for (uint32_t g = 0; g < ng; g++) gbase[g] = nodes, nodes += slen[guide[g]];
    uint32_t *src = malloc((size_t)nodes * 4), *cluster = malloc((size_t)nodes * 4);
    float(*info)[4] = calloc(nodes, 16);
    uint32_t nsegs = 0, nbends = 0, nclusters = 0, *segs = malloc((size_t)nodes * 8), *bends = malloc((size_t)nodes * 16);
    float(*seg_meta)[4] = calloc(nodes, 16), (*bend_meta)[4] = calloc(nodes, 16);
    uint32_t *crow = malloc(((size_t)nodes + 1) * 4), *cnbr = malloc((size_t)nodes * 5 * 4), nnz = 0;
    uint32_t npinned = 0;
    for (uint32_t g = 0; g < ng; g++) {
        uint32_t s = guide[g], n = slen[s], b = gbase[g];
        for (uint32_t k = 0; k < n; k++) {
            uint32_t v = b + k, p = sstart[s] + k;
            float t = (float)k / (float)(n - 1);
            float d = 1e30f;
            for (uint32_t j = 0; j < nscalp; j++) {
                float dx = rest[p * 3] - scalp[j * 3], dy = rest[p * 3 + 1] - scalp[j * 3 + 1], dz = rest[p * 3 + 2] - scalp[j * 3 + 2];
                float q = dx * dx + dy * dy + dz * dz;
                if (q < d) d = q;
            }
            d = sqrtf(d);
            float mass = 0.002f * (1 - 0.35f * t), near = hsim_smooth(HSIM_FREE, HSIM_NEAR, d);
            int pinned = k == 0 || d < HSIM_PIN;
            npinned += pinned;
            src[v] = p;
            info[v][0] = mass, info[v][1] = mass * (HSIM_FOLLOW + (3600 - HSIM_FOLLOW) * near), info[v][2] = pinned, info[v][3] = (float)b;
            cluster[v] = nclusters + k / 4;
            if (k) segs[nsegs * 2] = v - 1, segs[nsegs * 2 + 1] = v, seg_meta[nsegs][1] = 60, nsegs++;
            if (k >= 2) {
                bends[nbends * 4] = v - 2, bends[nbends * 4 + 1] = v - 1, bends[nbends * 4 + 2] = v, bends[nbends * 4 + 3] = 0;
                bend_meta[nbends][0] = 0.02f * (1 - 0.45f * t), nbends++;
            }
            crow[v] = nnz;
            for (int o = -2; o <= 2; o++)
                if ((int)k + o >= 0 && (int)k + o < (int)n) cnbr[nnz++] = (uint32_t)((int)v + o);
        }
        nclusters += (n + 3) / 4;
    }
    crow[nodes] = nnz;
    // The coarse level: groups of four points along a strand, joined to those before and after.
    uint32_t *csize = calloc(nclusters, 4), *corow = malloc(((size_t)nclusters + 1) * 4), *conbr = malloc((size_t)nclusters * 3 * 4);
    float *cinv = malloc((size_t)nclusters * 4);
    for (uint32_t v = 0; v < nodes; v++) csize[cluster[v]]++;
    uint32_t cnnz = 0, c0 = 0;
    for (uint32_t g = 0; g < ng; g++) {
        uint32_t nc = (slen[guide[g]] + 3) / 4;
        for (uint32_t c = 0; c < nc; c++) {
            corow[c0 + c] = cnnz;
            if (c) conbr[cnnz++] = c0 + c - 1;
            conbr[cnnz++] = c0 + c;
            if (c + 1 < nc) conbr[cnnz++] = c0 + c + 1;
        }
        c0 += nc;
    }
    corow[nclusters] = cnnz;
    for (uint32_t c = 0; c < nclusters; c++) cinv[c] = 1.0f / (float)(csize[c] ? csize[c] : 1);
    // Every strand's three nearest guides (by their middles), weighted by nearness.
    struct hsim_weights *pw = calloc(npts, sizeof *pw);
    for (uint32_t s = 0; s < ns; s++) {
        uint32_t best[3] = {0, 0, 0};
        float bd[3] = {1e30f, 1e30f, 1e30f};
        for (uint32_t g = 0; g < ng; g++) {
            uint32_t q = guide[g];
            float dx = cen[s][0] - cen[q][0], dy = cen[s][1] - cen[q][1], dz = cen[s][2] - cen[q][2];
            float d = dx * dx + dy * dy + dz * dz;
            for (int k = 0; k < 3; k++)
                if (d < bd[k]) {
                    for (int j = 2; j > k; j--) bd[j] = bd[j - 1], best[j] = best[j - 1];
                    bd[k] = d, best[k] = g;
                    break;
                }
        }
        float w[3], sum = 0;
        for (int k = 0; k < 3; k++) w[k] = bd[k] < 1e29f ? 1.0f / (sqrtf(bd[k]) + 0.05f) : 0, sum += w[k];
        for (uint32_t k = 0; k < slen[s]; k++) {
            struct hsim_weights *o = &pw[sstart[s] + k];
            float t = (float)k / (float)(slen[s] - 1);
            for (int j = 0; j < 3; j++) {
                uint32_t gn = slen[guide[best[j]]];
                float f = t * (float)(gn - 1);
                uint32_t lo = (uint32_t)f < gn - 2 ? (uint32_t)f : gn - 2;
                o->lo[j] = gbase[best[j]] + lo, o->frac[j] = fminf(f - (float)lo, 1), o->w[j] = sum > 0 ? w[j] / sum : 0;
            }
        }
    }
    struct hsim *h = calloc(1, sizeof *h);
    h->nodes = nodes, h->npts = npts, h->nsegs = nsegs, h->nbends = nbends, h->nclusters = nclusters;
    h->nparts = (nodes + 63) / 64;
    h->src = hsim_buf(src, (size_t)nodes * 4, 1);
    h->info = hsim_buf(info, (size_t)nodes * 16, 1);
    h->segs = hsim_buf(segs, (size_t)nsegs * 8, 1);
    h->seg_meta = hsim_buf(seg_meta, (size_t)nsegs * 16, 1);
    h->bends = hsim_buf(bends, (size_t)nbends * 16, 1);
    h->bend_meta = hsim_buf(bend_meta, (size_t)nbends * 16, 1);
    h->csr_row = hsim_buf(crow, ((size_t)nodes + 1) * 4, 1);
    h->csr_nbr = hsim_buf(cnbr, (size_t)nnz * 4, 1);
    h->cluster_id = hsim_buf(cluster, (size_t)nodes * 4, 1);
    h->cluster_inv = hsim_buf(cinv, (size_t)nclusters * 4, 1);
    h->coarse_row = hsim_buf(corow, ((size_t)nclusters + 1) * 4, 1);
    h->coarse_nbr = hsim_buf(conbr, (size_t)cnnz * 4, 1);
    h->pw = hsim_buf(pw, (size_t)npts * sizeof *pw, 1);
    size_t n16 = (size_t)nodes * 16;
    h->tgt = hsim_buf(NULL, n16, 0), h->prev = hsim_buf(NULL, n16, 1), h->pin = hsim_buf(NULL, n16, 0);
    h->pos = hsim_buf(NULL, n16, 0), h->vel = hsim_buf(NULL, n16, 0), h->inertial = hsim_buf(NULL, n16, 0);
    h->candidate = hsim_buf(NULL, n16, 0), h->pred_disp = hsim_buf(NULL, n16, 0), h->grad = hsim_buf(NULL, n16, 0);
    h->raw_grad = hsim_buf(NULL, n16, 0), h->last_grad = hsim_buf(NULL, n16, 0), h->last_update = hsim_buf(NULL, n16, 0);
    h->update_out = hsim_buf(NULL, n16, 0), h->dir = hsim_buf(NULL, n16, 0);
    h->log_scale = hsim_buf(NULL, 32, 0);
    h->reduce_stats = hsim_buf(NULL, (size_t)h->nparts * 16, 0);
    h->h0 = hsim_buf(NULL, (size_t)nodes * 128, 0), h->v = hsim_buf(NULL, (size_t)nodes * 128, 0);
    h->pool_acc = hsim_buf(NULL, 128, 0);
    h->coarse_acc = hsim_buf(NULL, (size_t)nclusters * 128, 0);
    h->coarse_h = hsim_buf(NULL, (size_t)nclusters * 128, 0), h->coarse_out = hsim_buf(NULL, (size_t)nclusters * 128, 0);
    uint32_t *groot = malloc((size_t)ng * 8);
    for (uint32_t g = 0; g < ng; g++) groot[g * 2] = gbase[g], groot[g * 2 + 1] = slen[guide[g]];
    h->groot = hsim_buf(groot, (size_t)ng * 8, 1), h->nguides = ng, h->mean = hsim_buf(NULL, 32, 0);
    free(groot);
    h->frac = hsim_buf(NULL, (size_t)nodes * 4, 0), h->flag = hsim_buf(NULL, 16, 0), h->sm = hsim_buf(NULL, n16, 0);
    fprintf(stderr, "[metal] hair physics: %u guide strands of %u (%u points, %u pinned), %u rods, %u bends, %u groups\n", ng, ns,
            nodes, npinned, nsegs, nbends, nclusters);
    free(sstart), free(slen), free(cen), free(guide), free(gbase), free(src), free(cluster), free(info), free(segs), free(bends);
    free(seg_meta), free(bend_meta), free(crow), free(cnbr), free(csize), free(corow), free(conbr), free(cinv), free(pw);
    return h;
}

static void hsim_go(BLCompute *e, NSString *name, uint32_t groups, uint32_t tg)
{
    static NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *k;
    if (!k) k = [NSMutableDictionary new];
    id<MTLComputePipelineState> p = k[name];
    if (!p) {
        id<MTLComputePipelineState> made = nil;
        p = kernel_of(hsim_library(), name, &made);
        k[name] = p;
    }
    if (!groups) return;
    [e setComputePipelineState:p];
    [e dispatchThreadgroups:MTLSizeMake(groups, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
}

static void hsim_bytes(BLCompute *e, const void *p, NSUInteger n, NSUInteger at)
{
    NSUInteger o;
    id<MTLBuffer> b = upload(p, n, &o);
    [e setBuffer:b offset:o atIndex:at];
}

// From hair_run, before the strands are drawn: the captured points of `c` moved by the
// simulation (made on its first frame).
static void hsim_run(struct hair_cap *c)
{
    struct hair_swap *hs = c->hs;
    if (!hs || !hs->rest || hs->sim_failed) return;
    if (!hs->sim) {
        hs->sim = hsim_make(hs->rest, hs->npts, hs->ib.contents, hs->nidx, hs->scalp, hs->nscalp);
        if (!hs->sim) {
            hs->sim_failed = 1;
            fprintf(stderr, "[metal] hair physics: no strands of three points or more; the hair stays as animated\n");
            return;
        }
    }
    struct hsim *h = hs->sim;
    int cam = taa_world_cam(NULL);
    if (cam < 0) return;
    double fwd[4][4], inv[4][4];
    for (int k = 0; k < 4; k++) {
        const float(*m)[4] = taa_cams[cam].m;  // row 1 already has the narrower view's y
        fwd[0][k] = m[0][k] + c->sim_iv[0] * m[3][k];
        fwd[1][k] = m[1][k] - c->sim_iv[1] * m[3][k];
        fwd[2][k] = m[2][k], fwd[3][k] = m[3][k];
    }
    if (!invert4d(fwd, inv)) return;
    for (int r = 0; r < 4; r++)
        for (int k = 0; k < 4; k++) c->sim_fwd[r][k] = (float)fwd[r][k], c->sim_inv[r][k] = (float)inv[r][k];
    double now = CFAbsoluteTimeGetCurrent(), gap = now - h->last_t;
    int force = !h->last_t || h->last_frame + 1 != frames || gap > 0.25;
    float dt = force ? 1.0f / 60 : (float)fmin(fmax(gap, 1.0 / 240), 1.0 / 30);
    h->last_t = now, h->last_frame = frames;
    struct hsim_frame f;
    memcpy(f.inv, c->sim_inv, sizeof f.inv), memcpy(f.fwd, c->sim_fwd, sizeof f.fwd);
    f.nodes = h->nodes, f.npts = h->npts, f.nsegs = h->nsegs, f.nbends = h->nbends, f.alpha = 1, f.force = force;
    uint32_t wgN = (h->nodes + 63) / 64, wgR = ((h->nsegs > h->nodes ? h->nsegs : h->nodes) + 63) / 64;
    uint32_t wgC = (h->nclusters + 63) / 64, wgP = (h->npts + 63) / 64;
    id<MTLBuffer> weights = hsim_weights_buffer();
    BLCompute *e = stat_compute("hair_sim");
    hsim_bytes(e, &f, sizeof f, 0);
    [e setBuffer:c->cap offset:0 atIndex:1], [e setBuffer:h->src offset:0 atIndex:2], [e setBuffer:h->tgt offset:0 atIndex:3];
    [e setBuffer:h->flag offset:0 atIndex:4], [e setBuffer:h->prev offset:0 atIndex:5];
    hsim_go(e, @"hs_target", wgN, 64);
    [e setBuffer:h->tgt offset:0 atIndex:1], [e setBuffer:h->prev offset:0 atIndex:2], [e setBuffer:h->info offset:0 atIndex:3];
    [e setBuffer:h->flag offset:0 atIndex:4];
    hsim_go(e, @"hs_detect", wgN, 64);
    [e setBuffer:h->pos offset:0 atIndex:3], [e setBuffer:h->vel offset:0 atIndex:4];
    [e setBuffer:h->last_grad offset:0 atIndex:5], [e setBuffer:h->last_update offset:0 atIndex:6];
    [e setBuffer:h->log_scale offset:0 atIndex:7], [e setBuffer:h->flag offset:0 atIndex:8], [e setBuffer:h->info offset:0 atIndex:9];
    [e setBuffer:h->sm offset:0 atIndex:10];
    hsim_go(e, @"hs_reset", wgN, 64);
    [e setBuffer:h->tgt offset:0 atIndex:1], [e setBuffer:h->prev offset:0 atIndex:2], [e setBuffer:h->info offset:0 atIndex:3];
    [e setBuffer:h->mean offset:0 atIndex:4];
    hsim_go(e, @"hs_mean", 1, 256);
    [e setBuffer:h->pos offset:0 atIndex:4], [e setBuffer:h->mean offset:0 atIndex:5];
    hsim_go(e, @"hs_shift", wgN, 64);
    if (!h->rest_done) {
        [e setBuffer:h->tgt offset:0 atIndex:1], [e setBuffer:h->segs offset:0 atIndex:2], [e setBuffer:h->seg_meta offset:0 atIndex:3];
        [e setBuffer:h->bends offset:0 atIndex:4], [e setBuffer:h->bend_meta offset:0 atIndex:5];
        hsim_go(e, @"hs_rest", wgR, 64);
        h->rest_done = 1;
    }
    // tinyNeDO's step (tinynedo_metal_step), HSIM_SUBSTEPS substeps of HSIM_ITERS iterations,
    // with the rods' gradient added to its own.
    float sdt = dt / HSIM_SUBSTEPS;
    struct hsim_sim_params sp;
    memset(&sp, 0, sizeof sp);
    sp.num_verts = h->nodes, sp.dt = sdt, sp.gravity = 0, sp.damping = 4;  // no gravity: see the top
    sp.contact_r = 0.004f, sp.friction_eps = 0.01f, sp.query_radius = 0.03f, sp.rest_excl_r2 = 0.0064f;
    sp.ee_params[3] = 1;  // pinned points go to their targets
    sp.aniso_params[0] = sp.aniso_params[1] = 1, sp.aniso_params[3] = -1e9f;  // no floor
    struct hsim_dat_params dp;
    memset(&dp, 0, sizeof dp);
    // A point may move up to about 11 cm a step (tinyNeDO's own limit, 1.35 cm, held the swing
    // back); hs_len keeps the strands from stretching with it.
    dp.num_verts = h->nodes, dp.dt = sdt, dp.gamma = 0.85f, dp.safe_radius = sp.query_radius * 3.6f, dp.floor_y = -1e9f;
    static struct hsim_capsules none;
    struct hsim_nedo nu = {h->nodes, h->nparts, h->nclusters, 0};
    NSUInteger o_sp, o_dp, o_cap, o_nu;
    id<MTLBuffer> b_sp = upload(&sp, sizeof sp, &o_sp), b_dp = upload(&dp, sizeof dp, &o_dp);
    id<MTLBuffer> b_cap = upload(&none, sizeof none, &o_cap), b_nu = upload(&nu, sizeof nu, &o_nu);
    for (int sub = 0; sub < HSIM_SUBSTEPS; sub++) {
        f.alpha = (float)(sub + 1) / HSIM_SUBSTEPS;
        hsim_bytes(e, &f, sizeof f, 0);
        [e setBuffer:h->tgt offset:0 atIndex:1], [e setBuffer:h->prev offset:0 atIndex:2], [e setBuffer:h->info offset:0 atIndex:3];
        [e setBuffer:h->pin offset:0 atIndex:4];
        hsim_go(e, @"hs_pins", wgN, 64);
        [e setBuffer:b_sp offset:o_sp atIndex:0], [e setBuffer:h->pos offset:0 atIndex:1], [e setBuffer:h->vel offset:0 atIndex:2];
        [e setBuffer:h->inertial offset:0 atIndex:3], [e setBuffer:h->candidate offset:0 atIndex:4];
        [e setBuffer:h->pred_disp offset:0 atIndex:5], [e setBuffer:b_cap offset:o_cap atIndex:6], [e setBuffer:h->pin offset:0 atIndex:7];
        hsim_go(e, @"prepare_step", wgN, 64);
        [e setBuffer:b_dp offset:o_dp atIndex:0], [e setBuffer:h->frac offset:0 atIndex:1];
        hsim_go(e, @"dat_init", wgN, 64);
        [e setBuffer:b_dp offset:o_dp atIndex:0], [e setBuffer:b_cap offset:o_cap atIndex:1], [e setBuffer:h->pos offset:0 atIndex:2];
        [e setBuffer:h->vel offset:0 atIndex:3], [e setBuffer:h->candidate offset:0 atIndex:4];
        [e setBuffer:h->pred_disp offset:0 atIndex:5], [e setBuffer:h->frac offset:0 atIndex:6];
        hsim_go(e, @"dat_apply_pred", wgN, 64);
        for (int it = 0; it < HSIM_ITERS; it++) {
            // The physics' gradient: tinyNeDO's inertia and gravity, then the rods'.
            [e setBuffer:b_sp offset:o_sp atIndex:0], [e setBuffer:h->pos offset:0 atIndex:1], [e setBuffer:h->vel offset:0 atIndex:2];
            [e setBuffer:h->inertial offset:0 atIndex:3], [e setBuffer:h->candidate offset:0 atIndex:4];
            [e setBuffer:h->grad offset:0 atIndex:5], [e setBuffer:b_cap offset:o_cap atIndex:6];
            hsim_go(e, @"vertex_grad_sdf", wgN, 64);
            hsim_bytes(e, &f, sizeof f, 0);
            [e setBuffer:h->segs offset:0 atIndex:1], [e setBuffer:h->seg_meta offset:0 atIndex:2], [e setBuffer:h->bends offset:0 atIndex:3];
            [e setBuffer:h->bend_meta offset:0 atIndex:4], [e setBuffer:h->candidate offset:0 atIndex:5];
            [e setBuffer:h->grad offset:0 atIndex:6], [e setBuffer:h->pin offset:0 atIndex:7], [e setBuffer:h->info offset:0 atIndex:8];
            hsim_go(e, @"hs_rod_grad", wgR, 64);
            // The network (encodeNedoForward): reduce, encode, the coarse level, the update.
            [e setBuffer:b_nu offset:o_nu atIndex:0], [e setBuffer:h->grad offset:0 atIndex:1], [e setBuffer:h->raw_grad offset:0 atIndex:2];
            [e setBuffer:h->reduce_stats offset:0 atIndex:3], [e setBuffer:h->pool_acc offset:0 atIndex:4];
            [e setBuffer:h->coarse_acc offset:0 atIndex:5];
            hsim_go(e, @"nedo_reduce", wgN, 64);
            [e setBuffer:weights offset:0 atIndex:1], [e setBuffer:h->raw_grad offset:0 atIndex:2];
            [e setBuffer:h->last_grad offset:0 atIndex:3], [e setBuffer:h->last_update offset:0 atIndex:4];
            [e setBuffer:h->log_scale offset:0 atIndex:5], [e setBuffer:h->reduce_stats offset:0 atIndex:6];
            [e setBuffer:h->h0 offset:0 atIndex:7], [e setBuffer:h->v offset:0 atIndex:8];
            hsim_go(e, @"nedo_encode", wgN, 64);
            [e setBuffer:h->cluster_id offset:0 atIndex:1], [e setBuffer:h->v offset:0 atIndex:2];
            [e setBuffer:h->coarse_acc offset:0 atIndex:3];
            hsim_go(e, @"nedo_restrict", wgN, 64);
            [e setBuffer:weights offset:0 atIndex:1], [e setBuffer:h->cluster_inv offset:0 atIndex:2];
            [e setBuffer:h->coarse_row offset:0 atIndex:3], [e setBuffer:h->coarse_nbr offset:0 atIndex:4];
            [e setBuffer:h->coarse_acc offset:0 atIndex:5], [e setBuffer:h->coarse_h offset:0 atIndex:6];
            hsim_go(e, @"nedo_coarse1", wgC, 64);
            [e setBuffer:weights offset:0 atIndex:1], [e setBuffer:h->coarse_row offset:0 atIndex:2];
            [e setBuffer:h->coarse_nbr offset:0 atIndex:3], [e setBuffer:h->coarse_h offset:0 atIndex:4];
            [e setBuffer:h->coarse_out offset:0 atIndex:5];
            hsim_go(e, @"nedo_coarse2", wgC, 64);
            [e setBuffer:h->cluster_id offset:0 atIndex:1], [e setBuffer:h->h0 offset:0 atIndex:2];
            [e setBuffer:h->coarse_out offset:0 atIndex:3];
            hsim_go(e, @"nedo_prolong", wgN, 64);
            [e setBuffer:weights offset:0 atIndex:1], [e setBuffer:h->csr_row offset:0 atIndex:2];
            [e setBuffer:h->csr_nbr offset:0 atIndex:3], [e setBuffer:h->h0 offset:0 atIndex:4], [e setBuffer:h->v offset:0 atIndex:5];
            [e setBuffer:h->dir offset:0 atIndex:6], [e setBuffer:h->pool_acc offset:0 atIndex:7];
            hsim_go(e, @"nedo_update_mma", wgN, 32);
            [e setBuffer:weights offset:0 atIndex:1], [e setBuffer:h->raw_grad offset:0 atIndex:2];
            [e setBuffer:h->log_scale offset:0 atIndex:3], [e setBuffer:h->update_out offset:0 atIndex:4];
            [e setBuffer:h->dir offset:0 atIndex:5], [e setBuffer:h->pool_acc offset:0 atIndex:6];
            hsim_go(e, @"nedo_finish", wgN, 64);
            // The update applied (no contacts between strands: the whole step accepted).
            [e setBuffer:b_dp offset:o_dp atIndex:0], [e setBuffer:h->frac offset:0 atIndex:1];
            hsim_go(e, @"dat_init", wgN, 64);
            [e setBuffer:b_dp offset:o_dp atIndex:0], [e setBuffer:b_cap offset:o_cap atIndex:1], [e setBuffer:h->pos offset:0 atIndex:2];
            [e setBuffer:h->vel offset:0 atIndex:3], [e setBuffer:h->candidate offset:0 atIndex:4];
            [e setBuffer:h->update_out offset:0 atIndex:5], [e setBuffer:h->raw_grad offset:0 atIndex:6];
            [e setBuffer:h->last_grad offset:0 atIndex:7], [e setBuffer:h->last_update offset:0 atIndex:8];
            [e setBuffer:h->frac offset:0 atIndex:9];
            hsim_go(e, @"dat_apply_and_accept", wgN, 64);
            [e setBuffer:h->log_scale offset:0 atIndex:0];
            hsim_go(e, @"dat_commit_scale", 1, 1);
        }
        [e setBuffer:b_dp offset:o_dp atIndex:0], [e setBuffer:h->pos offset:0 atIndex:1], [e setBuffer:h->vel offset:0 atIndex:2];
        [e setBuffer:h->candidate offset:0 atIndex:3];
        hsim_go(e, @"finish_step", wgN, 64);
        // hs_len: npts carries the guide count, p1 the step's 1/dt.
        struct hsim_frame fl = f;
        fl.npts = h->nguides, fl.pad[1] = 1 / sdt;
        hsim_bytes(e, &fl, sizeof fl, 0);
        [e setBuffer:h->groot offset:0 atIndex:1], [e setBuffer:h->pos offset:0 atIndex:2], [e setBuffer:h->vel offset:0 atIndex:3];
        [e setBuffer:h->seg_meta offset:0 atIndex:4], [e setBuffer:h->info offset:0 atIndex:5];
        hsim_go(e, @"hs_len", (h->nguides + 63) / 64, 64);
    }
    f.pad[0] = HSIM_SMOOTH;
    hsim_bytes(e, &f, sizeof f, 0);
    [e setBuffer:h->tgt offset:0 atIndex:1], [e setBuffer:h->prev offset:0 atIndex:2], [e setBuffer:h->pos offset:0 atIndex:3];
    [e setBuffer:h->sm offset:0 atIndex:4];
    hsim_go(e, @"hs_keep", wgN, 64);
    [e setBuffer:c->cap offset:0 atIndex:1], [e setBuffer:h->pw offset:0 atIndex:2], [e setBuffer:h->sm offset:0 atIndex:3];
    hsim_go(e, @"hs_apply", wgP, 64);
    // The game's own fringe, swayed (hs_sway).
    if (c->hs->sway_buf) {
        struct hsim_frame fs = f;
        fs.force = force, fs.pad[0] = dt, fs.pad[1] = HSWAY_MAX;
        hsim_bytes(e, &fs, sizeof fs, 0);
        [e setBuffer:c->hs->sway_buf offset:0 atIndex:1], [e setBuffer:c->hs->sway_st offset:0 atIndex:3];
        [e setBuffer:h->mean offset:0 atIndex:4];
        hsim_go(e, @"hs_sway", 1, 1);
    }
    [e endEncoding];
}
