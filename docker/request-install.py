#!/usr/bin/env python3
"""Submit a package or skill installation request for local host approval."""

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

APT_RE = re.compile(r"^[a-z0-9][a-z0-9.+_-]{0,63}$")
PIP_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}(==[0-9A-Za-z._+-]+|>=[0-9A-Za-z._+-]+)?$")
SKILL_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
GITHUB_URL_RE = re.compile(r"^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(\.git)?$")
REL_PATH_RE = re.compile(r"^[A-Za-z0-9._/-]{1,128}$")


def validate_args(args, agent):
    req_type = args.type
    reason = (args.reason or "").strip()[:500]
    timeout = args.timeout

    if timeout < 1 or timeout > 3600:
        raise ValueError("--timeout must be between 1 and 3600 seconds")

    if req_type == "apt":
        if not (1 <= len(args.targets) <= 10):
            raise ValueError("Provide between 1 and 10 apt package names")
        for pkg in args.targets:
            if not APT_RE.match(pkg):
                raise ValueError(f"Invalid apt package name: {pkg}")
        return {
            "type": "apt",
            "packages": list(args.targets),
            "reason": reason,
        }

    if req_type == "pip":
        if not (1 <= len(args.targets) <= 10):
            raise ValueError("Provide between 1 and 10 pip package specs")
        for pkg in args.targets:
            if not PIP_RE.match(pkg):
                raise ValueError(f"Invalid pip package spec: {pkg}")
        return {
            "type": "pip",
            "packages": list(args.targets),
            "reason": reason,
        }

    if req_type == "skill-git":
        if len(args.targets) != 2:
            raise ValueError("Usage: request-install skill-git <skill-name> <https://github.com/owner/repo>")
        name, url = args.targets
        if not SKILL_NAME_RE.match(name):
            raise ValueError(f"Invalid skill name: {name}")
        if not GITHUB_URL_RE.match(url):
            raise ValueError(f"Invalid GitHub URL (must be https://github.com/owner/repo): {url}")
        return {
            "type": "skill-git",
            "name": name,
            "url": url,
            "reason": reason,
        }

    if req_type == "skill-local":
        if len(args.targets) != 2:
            raise ValueError(f"Usage: request-install skill-local <skill-name> <relative-path-in-/render/{agent}>")
        name, rel_path = args.targets
        if not SKILL_NAME_RE.match(name):
            raise ValueError(f"Invalid skill name: {name}")
        if (
            not REL_PATH_RE.match(rel_path)
            or rel_path.startswith("/")
            or ".." in rel_path.split("/")
        ):
            raise ValueError(f"Invalid relative path inside /render/{agent}: {rel_path}")
        return {
            "type": "skill-local",
            "name": name,
            "path": rel_path,
            "reason": reason,
        }

    raise ValueError(f"Unsupported request type: {req_type}")


def main():
    agent = pwd.getpwuid(os.getuid()).pw_name
    parser = argparse.ArgumentParser(
        prog="request-install",
        description="Request software or skill installation from the render PC owner.",
    )
    parser.add_argument(
        "type",
        choices=["apt", "pip", "skill-git", "skill-local"],
        help="Type of installation request",
    )
    parser.add_argument(
        "targets",
        nargs="+",
        help=f"Package names (apt/pip) or <skill-name> <url|relative-path-in-/render/{agent}> (skill-*)",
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

    try:
        payload = validate_args(args, agent)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    req_id = str(uuid.uuid4())
    payload["id"] = req_id
    payload["from_agent"] = agent
    payload["requested_at"] = datetime.now(timezone.utc).isoformat()

    spool_dir = os.path.join(SPOOL_ROOT, agent)
    os.makedirs(spool_dir, exist_ok=True)
    tmp_path = os.path.join(spool_dir, f"{req_id}.request.tmp")
    req_path = os.path.join(spool_dir, f"{req_id}.request.json")
    res_path = os.path.join(spool_dir, f"{req_id}.result.json")

    with open(tmp_path, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(payload, fh, indent=2)
    os.replace(tmp_path, req_path)

    print(f"Submitted install request {req_id} ({payload['type']}) for agent '{agent}'. Waiting for local approval on render PC...")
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
