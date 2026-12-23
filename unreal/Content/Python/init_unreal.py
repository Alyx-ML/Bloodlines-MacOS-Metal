"""Runs as the Unreal editor opens the project (unreal/README.md): sets Lumen to its lighter
path (Lumen Lite: medium global illumination and reflection quality, the irradiance field
final gather) and has the level's GameCamera follow the running game's camera, which the
game sends each frame when started with BL_UE_LINK=1 (metal_render.m ue_link_send): a UDP
packet to 127.0.0.1:47800, "BLUE", the frame number, then 14 floats: the camera's position,
its right, up and forward axes (the game's units and axes) and the projection's p00 and p11.
The editor's viewport looks through GameCamera while packets come in.

Tools drive the open editor through <project>/Saved/Remote (unreal/remote.py): each
<name>.py put there is run once (as <name>.running) and then moved to <name>.done, what
went wrong written beside it as <name>.err. setup.sh builds the level this way while the
project is open.
"""
import glob
import os
import traceback
import math
import socket
import struct

import unreal

from bl_lumen import lumen_ready

PORT = 47800
SCALE = 2.54
PACKET = struct.Struct("<4sI14f")


def lumen_lite():
    # (and the viewport kept drawing while the game's window is in front)
    for c in ("sg.GlobalIlluminationQuality 1", "sg.ReflectionQuality 1", "r.Lumen.FinalGatherMethod 0",
              "t.IdleWhenNotForeground 0"):
        unreal.SystemLibrary.execute_console_command(None, c)


class Link:
    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("127.0.0.1", PORT))
        self.sock.setblocking(False)
        self.cam = None
        self.piloted = False
        self.handle = unreal.register_slate_post_tick_callback(self.tick)
        unreal.log_warning("[bl] following the game's camera on 127.0.0.1:%d" % PORT)

    def camera(self):
        if self.cam is None or not unreal.SystemLibrary.is_valid(self.cam):
            eas = unreal.get_editor_subsystem(unreal.EditorActorSubsystem)
            self.cam = next((a for a in eas.get_all_level_actors() if a.get_actor_label() == "GameCamera"), None)
            self.piloted = False
        return self.cam

    def tick(self, dt):
        run_remote()
        last = None
        try:
            while True:
                data = self.sock.recv(256)
                if len(data) == PACKET.size and data[:4] == b"BLUE":
                    last = data
        except BlockingIOError:
            pass
        if last is None:
            return
        cam = self.camera()
        if cam is None:
            return
        _, frame, *f = PACKET.unpack(last)
        pos, up, fwd, p00 = f[0:3], f[6:9], f[9:12], f[12]
        loc = unreal.Vector(pos[0] * SCALE, -pos[1] * SCALE, pos[2] * SCALE)
        rot = unreal.MathLibrary.make_rot_from_xz(unreal.Vector(fwd[0], -fwd[1], fwd[2]), unreal.Vector(up[0], -up[1], up[2]))
        cam.set_actor_location_and_rotation(loc, rot, False, True)
        if p00 > 0:
            cam.camera_component.set_editor_property("field_of_view", math.degrees(2 * math.atan(1 / p00)))
        if not self.piloted:
            unreal.get_editor_subsystem(unreal.LevelEditorSubsystem).pilot_level_actor(cam)
            self.piloted = True


REMOTE = os.path.join(unreal.Paths.convert_relative_path_to_full(unreal.Paths.project_saved_dir()), "Remote")


def run_remote():
    for f in sorted(glob.glob(os.path.join(REMOTE, "*.py"))):
        running = f[:-3] + ".running"
        os.replace(f, running)
        try:
            exec(compile(open(running).read(), running, "exec"), {"__name__": "__remote__"})
        except Exception:
            open(f[:-3] + ".err", "w").write(traceback.format_exc())
        os.replace(running, f[:-3] + ".done")


if "-run=" not in unreal.SystemLibrary.get_command_line().lower():
    lumen_lite()
    lumen_ready()
    os.makedirs(REMOTE, exist_ok=True)
    try:
        link = Link()
    except OSError as e:
        unreal.log_warning("[bl] camera link not started: %s" % e)
