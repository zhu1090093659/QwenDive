#!/usr/bin/env python3
"""Serialise all Swift builds/tests on this Mac via an exclusive flock.
Usage: python3 macos/scripts/with_build_lock.py -- swift build --jobs 2
"""
import fcntl
import os
import subprocess
import sys
import time

LOCK_PATH = "/tmp/qwendive-mac-build.lock"

def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--":
        args = args[1:]
    if not args:
        print("usage: with_build_lock.py -- <command> [args...]", file=sys.stderr)
        return 2
    timeout_s = float(os.environ.get("QWENDIVE_BUILD_LOCK_TIMEOUT", "1200"))
    start = time.time()
    fd = os.open(LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o644)
    announced = False
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if not announced:
                print("[build-lock] waiting for another Swift build/test to finish...", file=sys.stderr, flush=True)
                announced = True
            if time.time() - start > timeout_s:
                print("[build-lock] timed out waiting for lock", file=sys.stderr, flush=True)
                os.close(fd)
                return 75
            time.sleep(1.0)
    waited = time.time() - start
    if waited >= 1.0:
        print(f"[build-lock] acquired after {waited:.1f}s", file=sys.stderr, flush=True)
    try:
        proc = subprocess.run(args)
        return int(proc.returncode)
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)

if __name__ == "__main__":
    sys.exit(main())
