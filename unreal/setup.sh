#!/bin/sh
# Makes the Unreal Engine 5 version's project for one map (unreal/README.md): writes the
# map's surfaces, props, lights and sky from the player's own game files
# (build/tests/ue_export, tools/ue_export_props.py) and the models it draws in play
# (tools/ue_models.py), copies this folder's settings and
# startup script into the project, then builds the level in Unreal's editor without a window
# (build_level.py). Run again, it keeps what was done by hand: the project's settings once
# made (Config/*.ini are copied only where missing) and what was added to the level. While
# the project is open in the editor, the level is built in that editor. It also builds the
# BloodlinesLink plugin, with which Play in Unreal plays the game (Xcode needed).
#
#   sh unreal/setup.sh [map]          (default sm_hub_1; after tools/build_tests.sh)
#
# The project is ~/Documents/Unreal Projects/BloodlinesUE (Unreal does not open projects
# whose path has characters outside ASCII, as the game's folder has). It holds the game's
# art and is never committed or shipped.
set -e
MAP="${1:-sm_hub_1}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
GAME="$(cd "$HERE/.." && pwd)"
ENGINE="${UE_ROOT:-/Users/Shared/Epic Games/UE_5.8}"
PROJ="$HOME/Documents/Unreal Projects/BloodlinesUE"
OUT="$PROJ/Export/$MAP"
BSP="$GAME/Unofficial_Patch/maps/$MAP.bsp"
[ -f "$BSP" ] || BSP="$GAME/Vampire/maps/$MAP.bsp"
OPEN=0
ps -axo command | grep -q "[U]nrealEditor.app/Contents/MacOS/UnrealEditor $PROJ" && OPEN=1
mkdir -p "$PROJ/Config" "$PROJ/Content/Python" "$OUT"
if [ ! -f "$PROJ/BloodlinesUE.uproject" ]; then
    cat > "$PROJ/BloodlinesUE.uproject" <<'EOF'
{
	"FileVersion": 3,
	"EngineAssociation": "5.8",
	"Category": "",
	"Description": "Bloodlines in UE5, drawn from the running game",
	"Plugins": [
		{ "Name": "PythonScriptPlugin", "Enabled": true },
		{ "Name": "EditorScriptingUtilities", "Enabled": true }
	]
}
EOF
fi
cp -n "$HERE/unreal/Config/"*.ini "$PROJ/Config/" 2>/dev/null || true
cp "$HERE/unreal/Content/Python/"*.py "$PROJ/Content/Python/"
# Playing the game in Unreal's window: the BloodlinesLink plugin, the project's own (empty) code
# module it needs to be built, and where the plugin finds the game (unreal/play_game.sh).
mkdir -p "$PROJ/Plugins"
rsync -a --delete "$HERE/unreal/Source/" "$PROJ/Source/"
rsync -a --delete --exclude Binaries --exclude Intermediate "$HERE/unreal/Plugins/BloodlinesLink/" "$PROJ/Plugins/BloodlinesLink/"
printf '[Game]\nLaunch=%s\n' "$HERE/unreal/play_game.sh" > "$PROJ/Config/BloodlinesLink.ini"
python3 - "$PROJ/BloodlinesUE.uproject" <<'EOF'
import json, sys
p = json.load(open(sys.argv[1]))
if not any(m.get("Name") == "BloodlinesUE" for m in p.get("Modules", [])):
    p.setdefault("Modules", []).append({"Name": "BloodlinesUE", "Type": "Runtime", "LoadingPhase": "Default"})
    json.dump(p, open(sys.argv[1], "w"), indent="\t")
EOF
"$ENGINE/Engine/Build/BatchFiles/Mac/Build.sh" BloodlinesUEEditor Mac Development -Project="$PROJ/BloodlinesUE.uproject" \
    -WaitMutex > "$PROJ/code_build.log" 2>&1 || { tail -30 "$PROJ/code_build.log"; echo "error: the plugin did not build (log: $PROJ/code_build.log)"; exit 1; }
"$HERE/build/tests/ue_export" "$BSP" "$OUT"
python3 "$HERE/tools/ue_export_props.py" "$MAP" "$OUT" --game "$GAME"
python3 "$HERE/tools/ue_models.py" "$MAP" "$OUT" --game "$GAME"  # the models the game draws in play
cp "$HERE/unreal/build_level.py" "$PROJ/build_level.py"
if [ $OPEN = 1 ]; then
    # The project is open: the build runs in that editor, which shows the result at once.
    W="${TMPDIR:-/tmp}/bl_build_$$.py"
    printf 'import os\nos.environ["BL_UE_EXPORT"] = %s\nos.environ["BL_UE_MAP"] = %s\nexec(compile(open(%s).read(), "build_level.py", "exec"), {"__name__": "__main__"})\n' \
        "'$OUT'" "'$MAP'" "'$PROJ/build_level.py'" > "$W"
    python3 "$HERE/unreal/remote.py" "$W"
    rm -f "$W"
    echo "project: $PROJ (built in the open editor)"
    exit 0
fi
BL_UE_EXPORT="$OUT" BL_UE_MAP="$MAP" "$ENGINE/Engine/Binaries/Mac/UnrealEditor-Cmd" "$PROJ/BloodlinesUE.uproject" \
    -run=pythonscript -script="$PROJ/build_level.py" -unattended -nopause -nosplash -stdout > "$PROJ/build_level.log" 2>&1
grep -E "\[bl\]|Error" "$PROJ/build_level.log" | grep -v "LogInit: Display" || true
echo "project: $PROJ"
