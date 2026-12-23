#!/usr/bin/env python3
"""Cancel one of your own queued or running render-submit / render-win jobs."""

import os
import re
import signal
import sys

JOB_ID_RE = re.compile(r"^[0-9a-f]{8}$")


def own_processes():
    """Yield (pid, parent pid, argv) for processes owned by the calling agent."""
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            if os.stat(f"/proc/{name}").st_uid != os.getuid():
                continue
            with open(f"/proc/{name}/cmdline", "rb") as fh:
                argv = fh.read().decode("utf-8", "replace").split("\0")
            with open(f"/proc/{name}/stat", "r", encoding="utf-8") as fh:
                ppid = int(fh.read().rpartition(")")[2].split()[1])
        except (OSError, ValueError, IndexError):
            continue
        yield int(name), ppid, argv


def main():
    if len(sys.argv) != 2 or not JOB_ID_RE.match(sys.argv[1]):
        print("Usage: render-cancel <job_id>", file=sys.stderr)
        return 2
    job_id = sys.argv[1]

    procs = list(own_processes())
    supervisors = {
        pid for pid, _ppid, argv in procs
        if "--__supervise__" in argv and argv[argv.index("--__supervise__") + 1] == job_id
    }
    # The supervisor's child is render-run, which passes SIGTERM on to the whole render.
    targets = [pid for pid, ppid, _argv in procs if ppid in supervisors]
    if not targets:
        print(f"Job '{job_id}' is not queued or running.", file=sys.stderr)
        return 1
    for pid in targets:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    print(f"JOB_CANCEL_SENT job_id={job_id} (confirm with: render-wait {job_id})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
