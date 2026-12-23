#!/bin/sh
# Builds the project as someone who downloads it would: copies only the files git has or
# would take (nothing ignored) to an empty folder and runs the README's build steps there.
# Finds a file that is needed but was never added.
#   tools/fresh_copy.sh "<game folder>" [module...]
# With modules named (zlib1 tier0, say) only those are translated afresh, and the others are
# copied from this folder's build: a minute or two instead of the whole translation.
# The copy is deleted when all steps pass, and kept, with its logs, when one fails.
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
GAME="$(cd "${1:?usage: fresh_copy.sh <game folder> [module...]}" && pwd)"
shift
DIR="$(mktemp -d "${TMPDIR:-/tmp}/fresh_copy.XXXXXX")"
COPY="$DIR/native"
mkdir "$COPY"
cd "$HERE"
# A file deleted but not yet committed as such is still in git's list.
git ls-files -co --exclude-standard | while IFS= read -r f; do
    if [ -f "$f" ]; then printf '%s\n' "$f"; fi
done > "$DIR/files.txt"
rsync -a --files-from="$DIR/files.txt" "$HERE/" "$COPY/"
# The submodule, at the commit this repository names.
git -C third_party/SR archive "$(git ls-files -s third_party/SR | awk '{print $2}')" |
    (mkdir -p "$COPY/third_party/SR" && tar -x -C "$COPY/third_party/SR")

cd "$COPY"
step() {  # name, command...
    name="$1"
    shift
    if "$@" > "$DIR/$name.log" 2>&1; then
        echo "ok   $name"
    else
        echo "FAIL $name (the log is $DIR/$name.log)" >&2
        tail -5 "$DIR/$name.log" >&2
        exit 1
    fi
}
step build_tools sh tools/build_tools.sh
step build_runtime sh tools/build_runtime.sh
step rebuild_all sh tools/rebuild_all.sh "$GAME" "$@"
if [ $# -gt 0 ]; then
    for m in $(grep -v '^#' modules/modules.txt); do
        [ -f "build/$m/$m.o" ] || cp -cR "$HERE/build/$m" build/
    done
fi
step link_boot sh tools/link_boot.sh
step build_tests sh tools/build_tests.sh
step runtime_unit sh tools/runtime_unit.sh
rm -rf "$DIR"
echo "a fresh copy builds"
