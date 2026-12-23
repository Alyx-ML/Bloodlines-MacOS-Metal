#!/bin/sh
# Builds the checks in tests/ besides boot (tools/link_boot.sh) and runtime_unit
# (tools/runtime_unit.sh) into native/build/tests/. Building runs none of them; each
# test's header says how to run it.
#
#   shader_test, bsp_check, map_damage, bake_view,   from the runtime's sources and objects
#   bake_maps, bake_check, ue_export, ue_scene_unit,
#   hair_sim_test
#   fs_smoke, render_loop                            with the recompiled modules, linked as
#                                                    boot is (left out, with a note, when a
#                                                    module is not built)
#
#   tools/build_tests.sh          (after tools/build_runtime.sh)
set -e
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/tools/build_lock.sh"  # one build at a time in build/
cd "$HERE/build"
mkdir -p tests
CC="clang -std=c2x -O2 -arch arm64 -mmacosx-version-min=26.0 -Wall -fobjc-arc -I../runtime -I../runtime/d3d9 -I runtime"
R=../runtime
# The map hooks bl_bsp.c calls when they are linked in (weak; the game has them, the tools not).
HOOKS="-Wl,-U,_bl_compass_note_map -Wl,-U,_bl_shadow_note_map -Wl,-U,_ue_scene_note_map -Wl,-U,_ue_scene_note_world -Wl,-U,_bl_audio_note_map"
# FSR 4's and MTSR's functions, built into the game only (link_boot.sh): null here.
FSR4_U="-Wl,-U,_fsr4mtl_create -Wl,-U,_fsr4mtl_encode -Wl,-U,_fsr4mtl_error -Wl,-U,_fsr4mtl_describe -Wl,-U,_bl_mtsr_create -Wl,-U,_bl_mtsr_encode"
# The renderer's answers lm_bake.m asks for when it is linked in (weak): none here.
RENDER_U="-Wl,-U,_bl_render_gi -Wl,-U,_bl_render_traces_reflections"
# They are built side by side; one that fails stops the script once all have ended.
jobs=""
start() { "$@" & jobs="$jobs $!"; }
finish() {
    failed=0
    for j in $jobs; do wait "$j" || failed=1; done
    jobs=""
    [ $failed = 0 ] || { echo "build_tests: a test did not build (above)" >&2; exit 1; }
}
# shellcheck disable=SC2086
start $CC ../tests/shader_test.m runtime/libbl_runtime.a $FSR4_U -framework Metal -framework Foundation -lcompression -o tests/shader_test
# shellcheck disable=SC2086
start $CC ../tests/bsp_check.c $R/bl_bsp.c $R/bl_props.c $HOOKS -lz -o tests/bsp_check
# shellcheck disable=SC2086
start $CC ../tests/bake_view.m ../tests/lm_denoise.m $R/d3d9/lm_bake.m $R/d3d9/mtl4.m $R/bl_bsp.c $R/bl_props.c $HOOKS $RENDER_U -lz -framework Metal -framework Foundation -lcompression \
    -framework CoreGraphics -framework ImageIO -o tests/bake_view
# shellcheck disable=SC2086
start $CC ../tests/bake_maps.m ../tests/lm_denoise.m $R/d3d9/lm_bake.m $R/d3d9/mtl4.m $R/bl_bsp.c $R/bl_props.c $HOOKS $RENDER_U -lz -framework Metal \
    -framework Foundation -framework CoreGraphics -framework ImageIO -lcompression -o tests/bake_maps
# shellcheck disable=SC2086
start $CC ../tests/bake_check.m $R/d3d9/lm_bake.m $R/d3d9/mtl4.m $R/bl_bsp.c $R/bl_props.c $HOOKS $RENDER_U -lz -framework Metal -framework Foundation \
    -lcompression -o tests/bake_check
# shellcheck disable=SC2086
start $CC ../tests/ue_export.c $R/bl_bsp.c $R/bl_props.c $HOOKS -lz -o tests/ue_export
# shellcheck disable=SC2086
start $CC -O1 -g -fsanitize=address ../tests/map_damage.c $R/bl_bsp.c $R/bl_props.c $HOOKS -lz -o tests/map_damage
start $CC ../tests/ue_scene_unit.c $R/d3d9/ue_scene.c -o tests/ue_scene_unit
start $CC -Wno-unused-function ../tests/hair_sim_test.m -framework Metal -framework Foundation -o tests/hair_sim_test
finish
echo "built: shader_test bsp_check map_damage bake_view bake_maps bake_check ue_export ue_scene_unit hair_sim_test in $HERE/build/tests"

objs=""
for m in $(grep -v '^#' "$HERE/modules/modules.txt"); do
    if [ ! -f "$m/$m.o" ] || [ ! -f "$m/${m}_exports.o" ]; then
        echo "build_tests: $m is not built (build/$m/$m.o): fs_smoke and render_loop left out" >&2
        exit 0
    fi
    objs="$objs $m/$m.o $m/${m}_exports.o"
done
: > tests/pilot_aliases.txt
for m in $(grep -v '^#' "$HERE/modules/modules.txt"); do
    [ -f "$m/${m}_aliases.txt" ] && cat "$m/${m}_aliases.txt" >> tests/pilot_aliases.txt
done
game_test() {  # source, output, more options
    src="$1" out="$2"
    shift 2
    rm -f "$out"  # a failed link must not leave the old one to pass the test below
    # shellcheck disable=SC2086
    clang -std=c2x -g -O2 -arch arm64 -mmacosx-version-min=26.0 -Wall -fobjc-arc -DPTROFS_64BIT=1 -I../runtime \
        -I../runtime/d3d9 -I runtime "$src" $objs $FSR4_U "$@" \
        -Wl,-export_dynamic -Wl,-force_load,runtime/libbl_runtime.a -Wl,-alias_list,tests/pilot_aliases.txt \
        -framework Metal -framework MetalFX -framework QuartzCore -framework AppKit -framework CoreGraphics \
        -framework CoreText -framework AudioToolbox -framework GameController -framework ImageIO \
        -framework AVFoundation -framework CoreMedia -framework CoreVideo -lcompression -lz -o "$out" 2>&1 | grep -v xcrun_db || true
    test -x "$out"
}
start game_test ../tests/fs_smoke.c tests/fs_smoke
start game_test ../tests/render_loop.m tests/render_loop
finish
echo "built: fs_smoke render_loop in $HERE/build/tests"
