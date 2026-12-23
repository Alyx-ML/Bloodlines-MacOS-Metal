"""A screenshot of the editor's viewport as it is now (after 90 frames, for Lumen to settle),
to <project>/Saved/Shots/cam.png; run by unreal/remote.py (unreal/compare.sh)."""
import os

import unreal

OUT = os.path.join(unreal.Paths.convert_relative_path_to_full(unreal.Paths.project_saved_dir()), "Shots", "cam.png")


class Later:
    def __init__(self):
        self.n = 0
        self.handle = unreal.register_slate_post_tick_callback(self.tick)

    def tick(self, dt):
        self.n += 1
        if self.n == 90:
            unreal.AutomationLibrary.take_high_res_screenshot(1280, 720, OUT)
        elif self.n > 92:
            unreal.unregister_slate_post_tick_callback(self.handle)


later = Later()
