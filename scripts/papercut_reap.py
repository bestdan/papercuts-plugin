#!/usr/bin/env python3
"""Report abandoned captures and remove the temp files they left behind.

    papercut_reap.py PROCESSED_DIR TEMP_DIR TTL_MINUTES

A run killed with SIGKILL runs no trap, so a later session start has to clean
up. Prints one metadata-only line per finding, for papercut-sweep.sh to log.

An accepted run leaves PROCESSED_DIR/<key>.inflight until it logs an outcome,
and holds a flock on <key>.lock for its whole life. The kernel drops that lock
however the run dies, so an inflight file whose lock is free was abandoned.

Temp files are judged by age: a run can die before it is accepted, and the
extractor's directory is not tied to a session by name. A machine that slept
can hold a live run older than the limit, so nothing as new as the oldest live
run is removed either.
"""

import fcntl
import os
import re
import shutil
import stat
import sys
import time

# How long before "accept" a run can have created its first temp file.
PRE_ACCEPT_SECS = 600

TEMP_NAME = re.compile(
    r"papercut-(capture\.[A-Za-z0-9]{6}(\.err|\.append\.err)?|extractor\.[A-Za-z0-9]{6})"
)


def report_abandoned(processed_dir):
    """Returns when the oldest run still alive was accepted, or None."""
    oldest_live = None
    for name in sorted(os.listdir(processed_dir)):
        if not name.endswith(".inflight"):
            continue
        path = os.path.join(processed_dir, name)
        lock = path[: -len(".inflight")] + ".lock"
        try:
            fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                accepted = os.stat(path).st_mtime
                oldest_live = min(accepted, oldest_live or accepted)
                continue
            with open(path, errors="replace") as f:
                detail = re.sub(r"[^A-Za-z0-9:_= -]", "_", f.read(200))
            os.unlink(path)
            print("abandoned reason=no-outcome " + detail)
        except OSError:
            pass  # it finished while we looked
        finally:
            os.close(fd)
    return oldest_live


def newest_mtime(path, info):
    if not stat.S_ISDIR(info.st_mode):
        return info.st_mtime
    with os.scandir(path) as entries:
        inner = [e.stat(follow_symlinks=False).st_mtime for e in entries]
    return max([info.st_mtime] + inner)


def remove_old_temp(temp_dir, cutoff):
    removed = 0
    for name in os.listdir(temp_dir):
        if not TEMP_NAME.fullmatch(name):
            continue
        path = os.path.join(temp_dir, name)
        try:
            # The temp dir can be shared: lstat, so a link is never followed,
            # and only this user's own entries.
            info = os.lstat(path)
            if info.st_uid != os.getuid() or newest_mtime(path, info) > cutoff:
                continue
            if stat.S_ISDIR(info.st_mode):
                shutil.rmtree(path)
            else:
                os.unlink(path)
            removed += 1
        except OSError:
            continue
    if removed:
        print("prune reason=abandoned-temp count=%d" % removed)


def main():
    processed_dir, temp_dir, ttl_minutes = sys.argv[1:4]
    cutoff = time.time() - int(ttl_minutes) * 60
    if os.path.isdir(processed_dir):
        oldest_live = report_abandoned(processed_dir)
        if oldest_live is not None:
            cutoff = min(cutoff, oldest_live - PRE_ACCEPT_SECS)
    if os.path.isdir(temp_dir):
        remove_old_temp(temp_dir, cutoff)


if __name__ == "__main__":
    main()
