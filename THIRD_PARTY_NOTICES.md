# Third-party notices

The project's own code is under the GNU General Public License, version 3 ([LICENSE](LICENSE)).
It uses the work of others, listed here with their terms.

## In this repository, or part of the built game

| Work | Used for | Licence |
| --- | --- | --- |
| [vtmb-tweaks](https://github.com/c6-dev/vtmb-tweaks) by c6 | Its fixes, redone as native code in `runtime/bl_vampire.c` and `modules/vampire/` | GPL, its repository holds the text of version 2 and names no version |
| [SR/SRW and llasm](https://github.com/M-HT/SR) by Roman Pauer (submodule `third_party/SR`) | Translates the game's code; its support headers are compiled in | MIT, some tools GPL or LGPL; see its README |
| [AMD FidelityFX Super Resolution 3](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK) (`third_party/fsr3`, `runtime/d3d9/fsr3_shaders.h`, `fsr3_native.inc`) | Anti-aliasing with the upscaler set to None | MIT, Copyright (C) 2026 Advanced Micro Devices, Inc. Only files that carry the MIT text are here. `license.md` is AMD's whole document; its first part is about other files |
| [tinyNeDO](https://github.com/wrong-nebula/tinyNeDO) (`third_party/nedo`) | The hair's movement | Apache 2.0, `third_party/nedo/LICENSE` and `NOTICE` |
| [Steam Audio](https://github.com/ValveSoftware/steam-audio) 4.8.1 by Valve (`third_party/steamaudio`) | The room echo | Apache 2.0, `third_party/steamaudio/LICENSE.md`; the libraries inside it are in `THIRDPARTY.md` |
| Screen-space shadows by Bend Studio (`contact_*` in `runtime/d3d9/metal_render.m`) | Contact shadows, changed to run in Metal | Apache 2.0, Copyright 2023 Sony Interactive Entertainment |
| [PBR Neutral tone mapper](https://github.com/KhronosGroup/ToneMapping) by the Khronos Group (`pbr_neutral` in `metal_render.m`) | A test tone map, rewritten in Metal | Apache 2.0 |
| Sample tone mapping code from the SIGGRAPH 2025 shading course (`filmic` in `metal_render.m`) | The filmic tone map, rewritten in Metal | MIT, Copyright (c) 2025 Polyphony Digital Inc. |
| [Godot Engine](https://github.com/godotengine/godot) and Intel's ASSAO (`ssil_*` in `metal_render.m`) | The filters of Bounced Light, rewritten in Metal | MIT, Copyright (c) 2016 Intel Corporation; Copyright (c) 2014-present Godot Engine contributors; Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur |
| [frostbitten-hair-webgpu](https://github.com/Scthe/frostbitten-hair-webgpu) (the hair strands in `metal_render.m`) | How strands are drawn, rewritten in Metal | MIT, Copyright (c) 2024 Marcin Matuszczyk |
| Cinzel and Cormorant Garamond (`assets/fonts`) | The pause menu's lettering | SIL Open Font License 1.1, texts beside the fonts |

`runtime/d3d9/ies_profiles.h` holds three light shapes worked out by `tools/ies_table.py`
from measurements that lamp makers publish. The makers' files are not here.

The Apache License 2.0 is in full in `third_party/nedo/LICENSE`. The files taken from
Apache 2.0 works in `metal_render.m` were changed: they were rewritten in Metal.

## Not in this repository

A build uses these only when they are on the Mac:

- FSR4Metal (`third_party/fsr4metal`), for AMD FSR 4: GPL code, and a model that is AMD's.
- MTSR (`MTSR/` beside this repository), an upscaler with its own terms.

The tools can use these programs. The player downloads them, and no part of them is here:
PBRify_Remix (CC0), Real-ESRGAN (BSD 3-Clause), SeedVR2 (Apache 2.0), CHORD (research only),
MakeHuman (CC0), Intel Open Image Denoise (Apache 2.0), Blender (GPL).

## The MIT licence

These terms apply to each work marked MIT above, with its own copyright line:

> Permission is hereby granted, free of charge, to any person obtaining a copy of this
> software and associated documentation files (the "Software"), to deal in the Software
> without restriction, including without limitation the rights to use, copy, modify, merge,
> publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons
> to whom the Software is furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all copies or
> substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
> INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
> PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
> FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
> OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
> DEALINGS IN THE SOFTWARE.
