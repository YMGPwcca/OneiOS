#!/usr/bin/env python3
"""A tiny stand-in for adb.exe: push into a fake device root and run root shell commands there.
Only the commands the transport adapter emits and the semantics of root() are modelled; no phone."""
import os, shlex, shutil, subprocess, sys

root = os.environ.get("FAKE_ADB_ROOT")
if not root:
    sys.exit(2)
args = sys.argv[1:]
if os.environ.get("FAKE_ADB_LOG"):
    open(os.environ["FAKE_ADB_LOG"], "a").write(repr(args) + "\n")
if len(args) >= 2 and args[0] == "-s":
    args = args[2:]
if not args:
    sys.exit(2)
verb = args[0]
rest = args[1:]

def dev(path):
    return root + path

if verb == "push":
    if len(rest) != 2:
        sys.exit(2)
    src, dst = rest
    os.makedirs(os.path.dirname(dev(dst)) or root, exist_ok=True)
    shutil.copyfile(src, dev(dst))
    print("1 file pushed")
    sys.exit(0)
if verb == "shell":
    if not rest:
        sys.exit(2)
    cmd = rest[-1]
    if cmd.startswith("su -c '") and cmd.endswith("'"):
        cmd = cmd[7:-1]
    if cmd == "sh -s":
        script = sys.stdin.read()
        sys.exit(subprocess.call(["sh", "-c", script]))
    # Translate the absolute stage paths to the fake root. The adapter's admission commands are the only users.
    translated = cmd.replace("/data/local/tmp", dev("/data/local/tmp"))
    if os.environ.get("FAKE_ADB_TAMPER") == "1" and "sha256sum" in translated and "run.sh" in translated:
        print("0" * 64 + "  " + translated.split()[-1])
        sys.exit(0)
    rc = subprocess.call(["sh", "-c", translated])
    sys.exit(rc)
sys.exit(2)
