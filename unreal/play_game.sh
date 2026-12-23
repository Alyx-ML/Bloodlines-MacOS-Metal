#!/bin/sh
# Started by the BloodlinesLink plugin when Play is pressed in Unreal (unreal/README.md): the
# recompiled game without a window of its own, sending its camera and what it draws over the
# world to Unreal and taking keys and mouse from it. Its log: build/ue_play/game.log.
# BL_UE_ARGS in Unreal's environment adds to the game's command line (+load autosave01, say).
HERE="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$HERE/build/ue_play"
cd "$HERE/build/tests" || exit 1
BL_UE_PLAY=1 BL_UE_LINK=47802 exec ./boot "$HERE/.." "-game Unofficial_Patch${BL_UE_ARGS:+ $BL_UE_ARGS}" > "$HERE/build/ue_play/game.log" 2>&1
