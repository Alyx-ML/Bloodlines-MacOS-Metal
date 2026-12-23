#!/usr/bin/env python3
"""Turns AMD FSR 3's upscaler shaders (third_party/fsr3, HLSL) into Metal for the
renderer's native-resolution smoothing (runtime/d3d9/fsr3_native.inc).

Each pass goes HLSL -> SPIR-V (dxc) -> MSL (spirv-cross), then:
  - the linear-clamp sampler becomes a constexpr sampler in the kernel (the renderer's
    compute encoder binds no samplers);
  - the kernel's textures and buffers are listed by name with their Metal indices, so
    the renderer binds each by what it is.
Writes runtime/d3d9/fsr3_shaders.h. Needs dxc and spirv-cross on PATH; the game build
does not (the header is checked in).

    python3 tools/fsr3_to_metal.py
"""
import json, os, re, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
NATIVE = os.path.dirname(HERE)
FSR3 = os.path.join(NATIVE, "third_party", "fsr3")
OUT = os.path.join(NATIVE, "runtime", "d3d9", "fsr3_shaders.h")

PASSES = ["prepare_inputs", "luma_pyramid", "shading_change_pyramid", "shading_change",
          "prepare_reactivity", "luma_instability", "accumulate"]

DEFINES = {
    "FFX_GPU": 1, "FFX_HLSL": 1, "FFX_HALF": 0,
    "FFX_FSR3UPSCALER_OPTION_HDR_COLOR_INPUT": 1,
    "FFX_FSR3UPSCALER_OPTION_LOW_RESOLUTION_MOTION_VECTORS": 1,  # render-size motion (the same size here)
    "FFX_FSR3UPSCALER_OPTION_JITTERED_MOTION_VECTORS": 0,
    "FFX_FSR3UPSCALER_OPTION_INVERTED_DEPTH": 0,
    "FFX_FSR3UPSCALER_OPTION_APPLY_SHARPENING": 0,  # the renderer's own sharpening follows
}
# Rows of the 32-bit atomic textures (emulated over buffers) are this many bytes apart.
ALIGN = 256

HELPERS = r"""
#include <metal_stdlib>
using namespace metal;
kernel void fsr3_clear(texture2d<float, access::write> t [[texture(0)]], constant float4 &v [[buffer(0)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x < t.get_width() && p.y < t.get_height()) t.write(v, p); }
kernel void fsr3_fill(device uint *b [[buffer(0)]], constant uint2 &vn [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i < vn.y) b[i] = vn.x; }
kernel void fsr3_depth(depth2d<float> d [[texture(0)]], texture2d<float, access::write> t [[texture(1)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x < t.get_width() && p.y < t.get_height()) t.write(float4(d.read(p)), p); }
"""


def run(cmd, cwd):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.returncode:
        sys.exit("%s failed:\n%s%s" % (cmd[0], r.stdout, r.stderr))


def main():
    for tool in ("dxc", "spirv-cross"):
        if not shutil.which(tool):
            sys.exit("needs %s on PATH" % tool)
    tmp = tempfile.mkdtemp()
    # The SDK's own layout: the shaders reach the core headers by a relative path.
    kit = os.path.join(tmp, "Kits", "FidelityFX")
    shutil.copytree(os.path.join(FSR3, "upscaler", "include"), os.path.join(kit, "upscalers", "fsr3", "include"))
    shutil.copytree(os.path.join(FSR3, "upscaler", "internal"), os.path.join(kit, "upscalers", "fsr3", "internal"))
    shutil.copytree(os.path.join(FSR3, "core"), os.path.join(kit, "api", "internal", "gpu"))
    inc = os.path.join(kit, "upscalers", "fsr3", "include", "gpu")
    passes = []
    for p in PASSES:
        hlsl = os.path.join(kit, "upscalers", "fsr3", "internal", "shaders", "ffx_fsr3upscaler_%s_pass.hlsl" % p)
        spv = os.path.join(tmp, p + ".spv")
        msl = os.path.join(tmp, p + ".metal")
        cmd = ["dxc", "-spirv", "-fspv-target-env=vulkan1.2", "-T", "cs_6_2", "-E", "CS", "-HV", "2021", "-I", inc,
               "-Fo", spv, hlsl]
        for k, v in DEFINES.items():
            cmd[1:1] = ["-D", "%s=%d" % (k, v)]
        run(cmd, tmp)
        run(["spirv-cross", "--msl", "--msl-version", "30000", "--msl-r32ui-linear-texture-align", str(ALIGN),
             "--rename-entry-point", "CS", "fsr3_" + p, "comp", spv, "--output", msl], tmp)
        src = open(msl).read()
        # The row alignment as a plain constant (a function constant makes the kernel need
        # specialising before it can be made).
        src = re.sub(r"constant uint spvLinearTextureAlignmentOverride \[\[function_constant\(\d+\)\]\];\n"
                     r"constant uint spvLinearTextureAlignment = .*?;", "constant uint spvLinearTextureAlignment = %d;" % ALIGN,
                     src)
        if "function_constant" in src:
            sys.exit("a function constant left in " + p)
        m = re.search(r"kernel void fsr3_%s\((.*?)\)\n\{" % p, src, re.S)
        if not m:
            sys.exit("no kernel in " + p)
        args = m.group(1)
        if "s_LinearClamp" in args:
            args = re.sub(r",?\s*sampler s_LinearClamp \[\[sampler\(0\)\]\]", "", args)
            body = "{\n    constexpr sampler s_LinearClamp(filter::linear, mip_filter::linear, address::clamp_to_edge);"
            src = src[:m.start()] + "kernel void fsr3_%s(%s)\n%s" % (p, args, body) + src[m.end():]
        if "sampler(" in args:
            sys.exit("another sampler in " + p)
        binds = re.findall(r"(\w+) \[\[(texture|buffer)\((\d+)\)\]\]", args)
        r = subprocess.run(["spirv-cross", spv, "--reflect"], capture_output=True, text=True, check=True)
        g = json.loads(r.stdout)["entryPoints"][0]["workgroup_size"]
        passes.append((p, src, binds, tuple(g)))
    shutil.rmtree(tmp)

    def cstr(s):
        return "\n".join('    "%s\\n"' % l.replace("\\", "\\\\").replace('"', '\\"') for l in s.split("\n"))

    # license.md holds two texts: one for some binary files, which are not used here, and the
    # MIT one the shaders carry themselves. The shaders' own is the one that goes with them.
    head = open(os.path.join(FSR3, "upscaler", "include", "ffx_fsr2.h")).read().split("#pragma once")[0]
    lic = "\n".join(l[2:].strip() for l in head.strip().split("\n") if l.startswith("//")).split("SDK.\n", 1)[1].strip()
    if not lic.startswith("Copyright") or "without restriction" not in lic:
        sys.exit("AMD's MIT text is not where it was")
    o = ["// Generated by tools/fsr3_to_metal.py from AMD FidelityFX FSR 3 (third_party/fsr3,",
         "// %s). Do not edit; run the script." % open(os.path.join(FSR3, "SOURCE.txt")).read().strip().split("\n")[0],
         "//", "// The shaders are AMD's, under this licence:", "//"]
    o += ["// " + l if l else "//" for l in lic.split("\n")]
    o += ["", "#define FSR3_ROW_ALIGN %d  // bytes between rows of the atomic textures (over buffers)" % ALIGN,
          "enum { %s, FSR3_PASSES };" % ", ".join("FSR3_" + p.upper() for p, *_ in passes), "",
          "struct fsr3_bind { const char *name; char kind; unsigned char index; };  // kind 't' texture, 'b' buffer",
          "struct fsr3_pass { const char *kernel, *source; unsigned group[3]; struct fsr3_bind binds[16]; };", "",
          "static const char fsr3_helpers[] =", cstr(HELPERS) + ";", "",
          "static const struct fsr3_pass fsr3_passes[FSR3_PASSES] = {"]
    for p, src, binds, g in passes:
        o.append("  {\"fsr3_%s\"," % p)
        o.append(cstr(src) + ",")
        o.append("   {%d, %d, %d}," % g)
        o.append("   {" + ", ".join('{"%s", \'%s\', %s}' % (n, k[0], i) for n, k, i in binds) + "}},")
    o.append("};")
    open(OUT, "w").write("\n".join(o) + "\n")
    print("wrote %s (%d passes)" % (OUT, len(passes)))
    for p, src, binds, g in passes:
        print("  %-24s group %s, %s" % (p, g, " ".join(n for n, *_ in binds)))


main()
