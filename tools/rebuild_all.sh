#!/bin/sh
# Re-translate game modules from their DLLs (full pipeline, SRW included).
#   rebuild_all.sh <game dir> [module ...]     default: every module in modules/modules.txt
# The DLL for each module is the file of that name (.dll, or .asi for the Miles
# providers) under <game dir> whose SHA-256 is
# pinned in modules/hashes.txt (the Unofficial Patch replaces some of the originals).
# Prints one line per module with its time; stops at the first failure.
set -e
if [ -z "$1" ]; then
    echo "usage: rebuild_all.sh <game dir> [module ...]" >&2
    exit 2
fi
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/tools/build_lock.sh"  # one build at a time in build/
GAME="$(cd "$1" && pwd)"
shift
MODULES="$*"
[ -n "$MODULES" ] || MODULES="$(grep -v '^#' "$HERE/modules/modules.txt")"
# One log per module, build/logs/<module>.log, overwritten by the next build of that
# module. Safe because the build lock lets only one build run at a time.
mkdir -p "$HERE/build/logs"
for m in $MODULES; do
    # A module may have several pinned versions; take the first one listed that is present.
    found=""
    for f in $(find "$GAME" -path "$HERE" -prune -o \( -iname "$m.dll" -o -iname "$m.asi" \) -print | tr ' ' '\001'); do
        f="$(printf '%s' "$f" | tr '\001' ' ')"
        found="$found$(shasum -a 256 "$f" | cut -d' ' -f1) $f
"
    done
    src=""
    for want in $(awk -v m="$m" '$2 == m { print $1 }' "$HERE/modules/hashes.txt"); do
        src="$(printf '%s' "$found" | awk -v h="$want" '$1 == h { sub(/^[^ ]* /, ""); print; exit }')"
        [ -n "$src" ] && break
    done
    if [ -z "$src" ]; then echo "$m: no DLL with the pinned hash under $GAME"; exit 1; fi
    # Which Unofficial Patch it is from: the pins after hashes.txt's 12.0 heading are 12.0's.
    ver="$(awk -v h="$want" '/^# Unofficial Patch 12.0/ { v = "12.0" } $1 == h { print v ? v : "11.1"; exit }' "$HERE/modules/hashes.txt")"
    if [ "$ver" = "12.0" ]; then
        echo "$m: warning: the Unofficial Patch 12.0 DLL ($src). 12.0's fixes live in its Windows loader," \
             "which this port does not run: the main menu flickers and lists only the 4:3 resolutions." \
             "Use 11.1's DLLs where you can." >&2
    fi
    start=$(date +%s)
    if sh "$HERE/tools/recompile_module.sh" "$src" "$m" > "$HERE/build/logs/$m.log" 2>&1; then
        echo "$m: ok, $(( $(date +%s) - start )) s"
        echo "$ver" > "$HERE/build/$m/patch_version"
    else
        echo "$m: FAILED after $(( $(date +%s) - start )) s (build/logs/$m.log)"
        grep -v xcrun "$HERE/build/logs/$m.log" | tail -5
        exit 1
    fi
done
# The modules 12.0 replaced must all be from one patch: 11.1's and 12.0's code do not mix.
mixed=""
for m in $(awk '/^# Unofficial Patch 12.0/ { on = 1; next } on && NF == 2 { print $2 }' "$HERE/modules/hashes.txt"); do
    [ -f "$HERE/build/$m/patch_version" ] && mixed="$mixed $m=$(cat "$HERE/build/$m/patch_version")"
done
case "$mixed" in
*=11.1*=12.0* | *=12.0*=11.1*)
    echo "error: these modules are from different Unofficial Patch versions:$mixed" >&2
    echo "Rebuild them all from one version (11.1 preferred)." >&2
    exit 1 ;;
esac
