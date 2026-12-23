#!/bin/sh
# The game's picture and Unreal's from the same camera, one above the other, for checking the
# Unreal Engine 5 version (unreal/README.md). Opens the project's editor if it is not open,
# runs the game once headless at a place with BL_UE_LINK=1 (frame 900 dumped; its camera
# goes to the editor), then has the editor take a screenshot through that camera.
#
#   sh unreal/compare.sh "x,y,z" out.png       (the game's units: where the player stands)
#
# One game run at a time; not while the game is open in a window.
set -e
SPOT="$1"
OUTPNG="$2"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE="${UE_ROOT:-/Users/Shared/Epic Games/UE_5.8}"
PROJ="$HOME/Documents/Unreal Projects/BloodlinesUE"
LOG="$HOME/Library/Logs/Unreal Engine/BloodlinesUEEditor/BloodlinesUE.log"
SHOT="$PROJ/Saved/Shots/cam.png"
if ! ps -axo command | grep -q "[U]nrealEditor.app/Contents/MacOS/UnrealEditor $PROJ"; then
    rm -f "$LOG"
    nohup "$ENGINE/Engine/Binaries/Mac/UnrealEditor.app/Contents/MacOS/UnrealEditor" "$PROJ/BloodlinesUE.uproject" \
        > "$PROJ/editor.out" 2>&1 &
    until grep -qE "following the game's camera|camera link not started" "$LOG" 2>/dev/null; do sleep 2; done
    sleep 30  # the level's shaders and Lumen's scene
fi
mkdir -p "$HERE/build/ue_ref"
cd "$HERE/build/tests"
BL_AUDIO=0 BL_UE_LINK=1 BL_DUMP_DIR=../ue_ref BL_DUMP_FRAME=900 BL_MAX_FRAMES=902 \
    BL_KEYS="600:50:1 610:t:FindPlayer().SetOrigin(($SPOT))~| 680:50:1" \
    ./boot "$HERE/.." "-game Unofficial_Patch +load autosave01 -console" > ../ue_ref/game.log 2>&1
cd "$HERE"
sleep 10
rm -f "$SHOT"
python3 unreal/remote.py unreal/shot_now.py
until [ -f "$SHOT" ]; do sleep 1; done
sleep 1
python3 - "$HERE/build/ue_ref/frame_900.png" "$SHOT" "$OUTPNG" <<'EOF'
import sys
from PIL import Image
a = Image.open(sys.argv[1]).convert("RGB").resize((960, 540))
b = Image.open(sys.argv[2]).convert("RGB").resize((960, 540))
c = Image.new("RGB", (960, 1080))
c.paste(a, (0, 0)), c.paste(b, (0, 540))
c.save(sys.argv[3])
EOF
echo "$OUTPNG"
