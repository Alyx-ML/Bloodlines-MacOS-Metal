#!/bin/sh
# Starts the game in a window.
#
#   tools/play.sh "/path/to/Bloodlines" ["command line"]
#
# The folder is your copy of the game (the one that holds Vampire.exe). Without a command
# line the game starts with the Unofficial Patch when its folder is there (tests/boot.c).
# Build first: see "Building" in README.md.
set -e
HERE="$(cd "$(dirname "$0")/.." && pwd)"
if [ -z "$1" ] || [ ! -d "$1" ]; then
    echo "usage: tools/play.sh \"/path/to/Bloodlines\" [\"command line\"]" >&2
    exit 1
fi
if [ ! -x "$HERE/build/tests/boot" ]; then
    echo "play: the game is not built yet (README.md, Building)" >&2
    exit 1
fi
GAME="$(cd "$1" && pwd)"
shift
cd "$HERE/build/tests"
BL_WINDOW=1 exec ./boot "$GAME" "$@"
