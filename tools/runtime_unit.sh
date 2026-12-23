#!/bin/sh
# Build and run the runtime checks that need no game files, linked with the runtime's own
# objects: tests/runtime_unit.c, then tests/objects_unit.c (the D3D9 object table under
# threads) and tests/face_remodel_unit.c (map faces swapped for remodels). The runtime is built again first when any of its sources is newer than it.
set -e
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/tools/build_lock.sh"  # one build at a time in build/
OBJ="$HERE/build/runtime/obj"
OUT="$HERE/build/tests"
LIB="$HERE/build/runtime/libbl_runtime.a"
if [ ! -f "$LIB" ] || [ -n "$(find "$HERE/runtime" -newer "$LIB" -type f | head -1)" ]; then
    sh "$HERE/tools/build_runtime.sh"
fi
mkdir -p "$OUT"
cd "$HERE/build/runtime"
unit() {  # source, output, objects...
    src="$1" out="$2"
    shift 2
    clang -std=c2x -O1 -arch arm64 -mmacosx-version-min=26.0 -Wall -DPTROFS_64BIT=1 -I. \
        -I"$HERE/runtime" -I"$HERE/runtime/d3d9" -I"$HERE/third_party/SR/SR/llasm-support" "$src" "$@" -o "$out"
}
unit "$HERE/tests/runtime_unit.c" "$OUT/runtime_unit" \
    "$OBJ/bl_codepage.o" "$OBJ/bl_thread.o" "$OBJ/bl_format.o" "$OBJ/bl_vm.o" "$OBJ/bl_crash.o" "$OBJ/bl_loader.o" \
    "$OBJ/dinput8.o" "$OBJ/d3d9_shader.o" "$OBJ/bl_special.o" "$OBJ/bl_user32.o" "$OBJ/bl_zlib.o" -lz
unit "$HERE/tests/objects_unit.c" "$OUT/objects_unit" "$OBJ/d3d9_objects.o" "$OBJ/bl_vm.o" "$OBJ/bl_crash.o"
unit "$HERE/tests/face_remodel_unit.c" "$OUT/face_remodel_unit" "$OBJ/prop_remodel.o" "$OBJ/prop_smooth.o"
"$OUT/runtime_unit"
"$OUT/objects_unit"
"$OUT/face_remodel_unit"
