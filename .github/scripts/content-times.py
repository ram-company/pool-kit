"""Gives every tracked file a modification time made from its content, so a build restored from a cache rebuilds only what changed."""

import os
import subprocess

for entry in subprocess.check_output(["git", "ls-tree", "-r", "-z", "HEAD"], text=True).split("\0"):
    if not entry:
        continue
    (mode, _, blob), path = entry.split("\t")[0].split(), entry.split("\t")[1]
    if mode in ("100644", "100755"):
        seconds, nanoseconds = 10**9 + int(blob[:7], 16), int(blob[7:14], 16)
        os.utime(path, ns=(seconds * 10**9 + nanoseconds,) * 2)
