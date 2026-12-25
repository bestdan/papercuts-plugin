#!/usr/bin/env python3
"""Run a command so that it outlives the session that started it.

    papercut_detach.py COMMAND [ARG...]     (stdin is passed to COMMAND)

A new session (setsid) is enough when the host closes by signalling its own
process or process group. It is not enough on Linux when the host runs each
agent in a systemd scope and closes it by killing the cgroup: a cgroup kill is
SIGKILL to every member, whatever its session or parent. So where a systemd
user manager answers, the command also moves into a transient scope of its own.
`--scope` (not a service) because a scope keeps this process's environment,
stdin and open descriptors. Anywhere else (macOS, containers) setsid is all
there is.

COMMAND is given descriptor 3 and must close it once it is running. The caller
waits for that, briefly, so the hook does not return -- letting the host tear
the session down -- while COMMAND is still inside the host's cgroup.

Exits non-zero only if nothing was started, so the caller can run it inline.
"""

import os
import select
import shutil
import subprocess
import sys

# Claude Code gives all SessionEnd hooks 1.5 seconds, and a plugin's own
# `timeout` does not raise that.
READY_WAIT_SECS = 1.0
SCOPE_PROBE_SECS = 5
SCOPE = ["systemd-run", "--user", "--scope", "--quiet", "--collect"]


def scope_available():
    if not sys.platform.startswith("linux") or not shutil.which(SCOPE[0]):
        return False
    try:
        probe = subprocess.run(
            SCOPE + ["true"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=SCOPE_PROBE_SECS,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return probe.returncode == 0


def run_child(command, ready_fd):
    os.setsid()
    # Claude Code waits on a hook's output pipes; holding them would stall exit.
    devnull = os.open(os.devnull, os.O_WRONLY)
    os.dup2(devnull, 1)
    os.dup2(devnull, 2)
    if ready_fd != 3:
        os.dup2(ready_fd, 3)
        os.close(ready_fd)
    prefix = SCOPE if scope_available() else []
    # Set after the probe, which must not inherit it.
    os.set_inheritable(3, True)
    os.execvp((prefix + command)[0], prefix + command)


def main():
    command = sys.argv[1:]
    if not command:
        return 2
    read_fd, write_fd = os.pipe()
    if os.fork() == 0:
        try:
            os.close(read_fd)
            run_child(command, write_fd)
        finally:
            os._exit(1)
    os.close(write_fd)
    select.select([read_fd], [], [], READY_WAIT_SECS)
    return 0


if __name__ == "__main__":
    sys.exit(main())
