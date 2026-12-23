#!/usr/bin/env python3
"""Runs a Python script in the open Unreal editor, for checking the Unreal Engine 5 version
without touching the editor by hand (unreal/README.md): drops it in the project's
Saved/Remote, which the editor's startup script (init_unreal.py) runs each tick, and waits
for it to be taken.

    python3 unreal/remote.py <script.py>
"""
import os
import shutil
import sys
import time

remote = os.path.expanduser("~/Documents/Unreal Projects/BloodlinesUE/Saved/Remote")
name = "r%d" % int(time.time() * 1000)
os.makedirs(remote, exist_ok=True)
shutil.copyfile(sys.argv[1], os.path.join(remote, name + ".tmp"))
os.replace(os.path.join(remote, name + ".tmp"), os.path.join(remote, name + ".py"))
# Taken within a minute while the editor is open; then as long as it runs (a level build
# takes minutes).
for k in range(10 ** 9):
    if k > 600 and not os.path.exists(os.path.join(remote, name + ".running")) and \
            os.path.exists(os.path.join(remote, name + ".py")):
        break
    if os.path.exists(os.path.join(remote, name + ".done")):
        time.sleep(0.2)
        err = os.path.join(remote, name + ".err")
        if os.path.exists(err):
            sys.exit(open(err).read())
        print("ran")
        sys.exit(0)
    time.sleep(0.1)
sys.exit("the editor did not take it (is the project open?)")
