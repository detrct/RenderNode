#!/usr/bin/env python3
"""Wait safely (reconnect-proof) for a detached render-submit job to complete."""

import json
import os
import pwd
import re
import sys
import time

JOB_ID_RE = re.compile(r"^[0-9a-f]{8}$")
POWER_FILE = "/run/rig-power/power-state.json"
ACTIVE_FILE = "/var/lib/render-queue/active.json"


def read_json(path):
    try:
        with open(path, "r", encoding="utf-8-sig") as fh:
            return json.load(fh)
    except (OSError, ValueError, json.JSONDecodeError):
        return None


def main():
    args = sys.argv[1:]
    if not args or args[0] in ("-h", "--help"):
        print("Usage: render-wait <job_id> [--timeout 3600] [--json]")
        return 0 if args else 2

    job_id = args[0].strip().lower()
    if not JOB_ID_RE.match(job_id):
        print(f"ERROR: Invalid job_id '{job_id}'. Expected 8 hex characters.", file=sys.stderr)
        return 2

    timeout = 3600
    as_json = False
    i = 1
    while i < len(args):
        if args[i] == "--timeout" and i + 1 < len(args):
            timeout = max(1, min(86400, int(args[i + 1])))
            i += 2
        elif args[i] == "--json":
            as_json = True
            i += 1
        else:
            i += 1

    agent = pwd.getpwuid(os.getuid()).pw_name
    renders_dir = f"/render/{agent}/renders"
    done_path = os.path.join(renders_dir, f"{job_id}.done.json")
    status_path = os.path.join(renders_dir, f"{job_id}.status.json")

    if not os.path.exists(done_path) and not os.path.exists(status_path):
        print(f"ERROR: Job '{job_id}' not found in {renders_dir}.", file=sys.stderr)
        return 1

    deadline = time.monotonic() + timeout
    last_note = 0.0
    while time.monotonic() < deadline:
        if os.path.exists(done_path):
            done = read_json(done_path)
            if isinstance(done, dict):
                if as_json:
                    print(json.dumps(done, indent=2))
                else:
                    print(
                        f"JOB_DONE job_id={job_id} status={done.get('status')} "
                        f"exit_code={done.get('exit_code')} duration={done.get('duration_seconds')}s"
                    )
                    outs = done.get("outputs") or []
                    if outs:
                        print("Outputs:")
                        for o in outs:
                            print(f"  {o}")
                    else:
                        print("Outputs: (none created/modified in renders/)")
                    print(f"Log: {done.get('log')}")
                return int(done.get("exit_code", 0))

        now = time.monotonic()
        if (now - last_note) >= 15 and not as_json:
            pwr = read_json(POWER_FILE) or {"on_ac_power": True}
            if not pwr.get("on_ac_power", True):
                pct = pwr.get("battery_percent")
                pct_s = f" ({pct}%)" if pct is not None else ""
                print(
                    f"[POWER-GUARD] Job {job_id} paused — rig is on battery{pct_s}. "
                    f"Please ask the user to plug in the charger.",
                    file=sys.stderr,
                    flush=True,
                )
            else:
                act = read_json(ACTIVE_FILE)
                if isinstance(act, dict) and act.get("agent") and act.get("agent") != agent:
                    print(
                        f"[RENDER-QUEUE] Waiting for agent '{act.get('agent')}' ({act.get('description')})...",
                        file=sys.stderr,
                        flush=True,
                    )
            last_note = now

        time.sleep(1.0)

    print(f"TIMEOUT: Job '{job_id}' did not finish within {timeout}s.", file=sys.stderr)
    return 124


if __name__ == "__main__":
    sys.exit(main())
