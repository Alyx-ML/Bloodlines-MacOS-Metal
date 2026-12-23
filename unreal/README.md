# The Unreal Engine 5 version (one street)

The game keeps running as it does now: the recompiled game in `build/tests/boot` runs all
of its logic, scripts, physics, saves and sound. Unreal Engine 5 draws the same place with
Lumen's lighting. So far this is sm_hub_1 (Santa Monica) only: its streets, buildings,
props, lamps and sky, the people and everything else the game draws as a model, its doors,
and its HUD and menus over Unreal's picture, with Unreal's camera following the game's.
There are no other maps yet, and nothing that players can install.

## What is here

- `setup.sh`: makes the project for a map. It writes the map from the player's own files
  (`build/tests/ue_export` for the surfaces and lights, `tools/ue_export_props.py` for the
  props, sky, decals and textures), then builds the level in Unreal without a window
  (`build_level.py`). Run again, it keeps what was done by hand: the project's settings
  once made, and whatever was added to the level (the sky and weather systems, the post
  process). It replaces only what it placed itself, the outliner folders World, Props,
  Lights and Decals. While the project is open in the editor, the build runs inside it
  (through `remote.py`) and the street changes in place: there is no need to close the
  editor. Files that have not changed since they were last imported are not imported
  again, so a rebuild takes about half a minute. The level's changes are left unsaved for
  you to save.
- `Config/`: the project's settings. Lumen handles light on its lighter path ("Lumen Lite"
  in Epic's Lumen performance guide): medium global illumination quality, and the
  irradiance field final gather (`r.Lumen.FinalGatherMethod 0`). Reflections are screen
  space (`r.ReflectionMethod=2`, and on every post process volume), for speed. There is no
  baked lighting.
- `Content/Python/init_unreal.py`: runs as the editor opens. It applies the Lumen Lite
  settings, gives new meshes two-sided distance fields (below), and points the viewport
  through the level's `GameCamera`, which follows the camera the game sends.
- `compare.sh`: the game's picture above Unreal's from the same camera, for checking.
- `Plugins/BloodlinesLink` and `Source/`: playing the game in Unreal's window (below).
  `setup.sh` copies them into the project and builds them (Xcode is needed); the project's
  own module in `Source/` is empty and is there only so the plugin can be built.
- `play_game.sh`: how the plugin starts the game.

The project lives at `~/Documents/Unreal Projects/BloodlinesUE`, because Unreal will not
open a project whose path has characters outside ASCII, as the game's folder does. It
holds the game's art, so it is never committed or shipped.

## Running it

    sh tools/build_tests.sh && sh unreal/setup.sh sm_hub_1

The editor can stay open throughout.

Open the project in Unreal Editor 5.8, then start the game with `BL_UE_LINK=1`. Each frame
the game sends its camera over UDP to 127.0.0.1:47800 (`metal_render.m` ue_link_send),
and the viewport follows it.

## Playing it in Unreal's window (step 2, part 1)

Press Play in the editor (or open the project with `-game`). The BloodlinesLink plugin
starts the game through `play_game.sh`, with no window of its own and `BL_UE_PLAY=1`, and
then each frame:

- the game's camera (UDP 127.0.0.1:47802) moves a camera actor that the player's view
  follows;
- what the game draws over the world, its HUD, menus and loading screens, is laid over
  Unreal's picture, with the game's cursor when it shows one. The game clears its own
  world view to transparent as it ends (`metal_render.m` post_run) and hands each finished
  frame over in the shared memory `/bl_ue_hud` (ue_hud_send). Its alpha there is the
  coverage, so the plugin lays it on as already multiplied by its alpha;
- keys, mouse moves, buttons and the wheel given to Unreal's viewport go to the game (UDP
  127.0.0.1:47801, `bl_cocoa.m` ue_input), into the same paths as the game's own window.
  Esc goes to the game too; Shift+F1 frees the mouse in the editor as usual, and Stop
  ends play and the game together. Quitting from the game's menu stops play.

Unreal never renders this project at the Retina screen's full resolution: the plugin sets
`r.Editor.Viewport.HighDPI 0`, and `Config/DefaultEngine.ini` has
`bAllowHighDPIInGameMode=False`.

Without a window of its own the game keeps its 60 frames a second cap (`BL_FPS_MAX`). Its
log is `build/ue_play/game.log`. With `BL_UE_NO_LAUNCH=1` in the editor's environment
the plugin does not start the game and waits for one started by hand with `BL_UE_PLAY=1`.
`BL_UE_ARGS` adds to the game's command line (`+load autosave01` starts in a save), and
`BL_UE_SHOT=n` takes a screenshot at play's nth tick (`Saved/Screenshots`) and quits, for
checking.

## The game's models, doors and lights in play (step 2, part 2)

In play, Unreal also shows everything the game draws as a model, posed as the game poses
it each frame: the people, the player's arms and weapons, cars, doors, signs, and the props
the game moves or changes. Unreal draws them; the game no longer does.

- **Models:** `tools/ue_models.py` lists every strip of every model in the game's and the
  patch's files (`build/ue_scene/index.txt`; a model is drawn a strip at a time, each with
  its bones loaded in its own slots of the vertex shader's constants), and writes each model
  the map can draw as glTF for Unreal: those its entities name, the player's bodies and
  weapons, and those the game was seen drawing there (`build/ue_play/models_seen_<map>.txt`,
  written in play). Skinned models get a flat skeleton, every bone under one root at the
  origin, so a bone's place in the world is exactly the matrix the game gives it.
  `build_level.py` imports them at `/Game/Models/<stem>/`. Characters take the port's own
  maps for their textures (`build/textures/characters`: upscaled colour, normal and
  roughness maps).
- **Each frame** (`runtime/d3d9/ue_scene.c`): the game knows a draw as a strip by its
  triangles (the SHA-1 of their vertex numbers, as remodels are known) and one checked
  point, at any level of detail (characters have up to seven, simpler further away), and
  reads its bones' matrices from the constants. Lookalike models share parts (one body under
  several heads), so a strip can be part of several; the texture drawn narrows them (the
  index gives each strip's material). The strips are put together into the models drawn by
  the bones they share, and each is the model that has all of them. It leaves out the
  map's static props (Unreal has those already) and hands the frame over in the shared
  memory `/bl_ue_scene`. `tools/ue_scene_check.py` checks this without the game: eight
  people, lookalikes side by side and at several levels of detail, drawn strip by strip
  through `build/tests/ue_scene_unit` (built from `tests/ue_scene_unit.c` and `ue_scene.c`). The plugin shows each model with the
  game's bones (a poseable mesh, or a static mesh for one-bone models) and hides the rest.
  The props the game moves are tagged `bl_dynamic` in the level and hidden in play, so the
  game's own copies show instead.
- **Doors and other brush entities** (lifts, windows, `func_brush`): `tests/ue_export`
  writes each as its own mesh in its own space (`brush_<model>.obj`, `brushes.json`),
  placed where it stands and tagged `bl_brush_<model>`. The game draws one with its matrix
  in the same constants, and its draws are known by their corners; the plugin moves each
  as the game does.
- **Lights:** lights with a light style (flickering or switched) are tagged
  `bl_style_<n>`, and the plugin sets their brightness from the engine's light styles each
  frame. The engine's dynamic lights (muzzle flashes, fire) become point lights. Both come
  from the engine's own tables (`runtime/bl_engine_lights.c`).

The player's own body in first person is the game's (it draws it under the camera with the
head shrunk away, `bl_client.c`), so Unreal shows it the same way.

After `setup.sh` has rebuilt the plugin, the editor has to be restarted to load it.

Not yet: the port's character rebuilds (`char_remodel.c`) and hair; the 15 models with
several models in one body part (door knobs, a few monsters), which the reader refuses.

## How the map is carried over

- **Units and axes:** a game unit is 2.54 cm. Unreal's y is the game's y negated. The OBJ
  files are written in the game's axes, because Unreal's OBJ importer turns y round
  itself. It keeps each triangle's corner order, though, which then faces inwards, so the
  triangles are written reversed.
- **Surfaces:** visible faces and displacements, cut into 1024-unit cubes (one mesh each,
  so each has its own distance field for Lumen, fine enough for thin walls), one material
  slot per texture. The map's walls are open shells seen from one side, which Unreal's
  distance fields leave out unless made "as if two-sided"; without that, Lumen's bounced
  light went through the walls to the sky. That setting can only be changed with the editor
  open, so `init_unreal.py` sets it on each new mesh. Materials
  that the map compiler copied into the map's packed files take the texture of the
  material they include.
- **Materials:** the port's colour texture where it has one (`build/hires`, its BC7
  textures decoded to PNG), else the game's (its SeedVR2 upscale where there is one), with
  the port's normal and roughness maps and how metallic it is (`M_SurfacePBR`). Glowing
  materials are lit from within, which Lumen spreads as light. Alpha-tested and
  see-through materials are masked and two-sided.
- **Props:** the port's remodels (`build/remodels`) in place of the game's meshes.
- **Lights:** as the lighting rebake gives them off (`lm_bake.m` bake_light): point and spot
  lights. Lamps with a fixture are 1.5 times stronger and shine from their globe. The blue
  fills are kept, without shadows and without Lumen bouncing them again, standing in for
  the light Lumen's medium quality bounces too little of. Strength is matched to the game's
  at 100 units away, with a fixed exposure.
- **Decals:** the map's infodecal entities (signs, stains, road markings), each put on the
  nearest visible face it falls on, with the texture's axes as the engine gives them, at the
  texture's own size times `$decalscale`.
- **Sky:** the game's skybox, unless the level has a sky system added by hand (Ultra
  Dynamic Sky), which then gives the sky and its light.
