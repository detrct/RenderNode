#!/usr/bin/env python3
"""Read log output for a detached render-submit job inside the agent's own folder."""

import os
import pwd
import re
import sys

JOB_ID_RE = re.compile(r"^[0-9a-f]{8}$")


def main():
    args = sys.argv[1:]
    if not args or args[0] in ("-h", "--help"):
        print("Usage: render-logs <job_id> [--tail 50]")
        return 0 if args else 2

    job_id = args[0].strip().lower()
    if not JOB_ID_RE.match(job_id):
        print(f"ERROR: Invalid job_id '{job_id}'.", file=sys.stderr)
        return 2

    tail_n = None
    if "--tail" in args:
        idx = args.index("--tail")
        if idx + 1 < len(args) and args[idx + 1].isdigit():
            tail_n = max(1, min(1000, int(args[idx + 1])))

    agent = pwd.getpwuid(os.getuid()).pw_name
    log_path = f"/render/{agent}/renders/{job_id}.log"
    if not os.path.exists(log_path):
        print(f"ERROR: Log not found for job '{job_id}'.", file=sys.stderr)
        return 1

    with open(log_path, "r", encoding="utf-8", errors="replace") as fh:
        lines = fh.readlines()
    if tail_n is not None:
        lines = lines[-tail_n:]
    sys.stdout.write("".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
