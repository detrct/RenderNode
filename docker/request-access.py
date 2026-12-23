#!/usr/bin/env python3
"""Request explicit owner approval to access another agent's folder inside /render."""

import argparse
import json
import os
import pwd
import re
import sys
import time
import uuid
from datetime import datetime, timezone

SPOOL_ROOT = "/var/spool/install-requests"
NAME_RE = re.compile(r"^[a-z][a-z0-9_-]{1,23}$")


def main():
    agent = pwd.getpwuid(os.getuid()).pw_name
    parser = argparse.ArgumentParser(
        prog="request-access",
        description="Request local owner approval to access another agent's folder in /render.",
    )
    parser.add_argument("target_agent", help="Name of the other agent folder inside /render")
    parser.add_argument(
        "--mode",
        choices=["ro", "rw"],
        default="ro",
        help="Requested access mode: ro (read-only, default) or rw (read/write)",
    )
    parser.add_argument(
        "--reason",
        default="",
        help="Short explanation shown in the local approval dialog",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=300,
        help="Seconds to wait for approval (default: 300)",
    )
    args = parser.parse_args()

    target = args.target_agent.strip()
    if not NAME_RE.match(target):
        print(f"ERROR: Invalid target agent name: {target}", file=sys.stderr)
        return 2
    if target == agent:
        print(f"ERROR: You already own /render/{agent}.", file=sys.stderr)
        return 2
    if args.timeout < 1 or args.timeout > 3600:
        print("ERROR: --timeout must be between 1 and 3600 seconds", file=sys.stderr)
        return 2

    req_id = str(uuid.uuid4())
    payload = {
        "id": req_id,
        "type": "folder-access",
        "from_agent": agent,
        "target": target,
        "mode": args.mode,
        "reason": (args.reason or "").strip()[:500],
        "requested_at": datetime.now(timezone.utc).isoformat(),
    }

    spool_dir = os.path.join(SPOOL_ROOT, agent)
    os.makedirs(spool_dir, exist_ok=True)
    tmp_path = os.path.join(spool_dir, f"{req_id}.request.tmp")
    req_path = os.path.join(spool_dir, f"{req_id}.request.json")
    res_path = os.path.join(spool_dir, f"{req_id}.result.json")

    with open(tmp_path, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(payload, fh, indent=2)
    os.replace(tmp_path, req_path)

    print(f"Submitted folder access request {req_id}: '{agent}' -> '/render/{target}' ({args.mode}). Waiting for local approval...")
    sys.stdout.flush()

    deadline = time.monotonic() + args.timeout
    while time.monotonic() < deadline:
        if os.path.exists(res_path):
            try:
                with open(res_path, "r", encoding="utf-8") as fh:
                    result = json.load(fh)
            except (OSError, json.JSONDecodeError):
                time.sleep(0.5)
                continue

            status = result.get("status", "unknown")
            output = result.get("output", "")
            print(f"Status: {status}")
            if output:
                print(output)
            try:
                os.remove(res_path)
            except OSError:
                pass
            return 0 if status == "approved" else 1
        time.sleep(1.0)

    print(f"TIMEOUT: No approval response received within {args.timeout}s for request {req_id}.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
