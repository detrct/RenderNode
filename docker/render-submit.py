#!/usr/bin/env python3
"""Submit a detached render job that survives SSH disconnects and writes .done.json."""

import json
import os
import pwd
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone

POWER_FILE = "/run/rig-power/power-state.json"
ACTIVE_FILE = "/var/lib/render-queue/active.json"


def read_power_state():
    try:
        with open(POWER_FILE, "r", encoding="utf-8-sig") as fh:
            info = json.load(fh)
        return {
            "on_ac_power": bool(info.get("on_ac_power", True)),
            "battery_percent": info.get("battery_percent"),
        }
    except (OSError, ValueError, json.JSONDecodeError):
        return {"on_ac_power": True, "battery_percent": None}


def atomic_write_json(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(data, fh, indent=2)
    os.replace(tmp, path)


def snapshot_dir(renders_dir):
    snap = {}
    try:
        for root, _dirs, files in os.walk(renders_dir):
            for f in files:
                if f.endswith((".status.json", ".done.json", ".log", ".tmp")):
                    continue
                fp = os.path.join(root, f)
                try:
                    st = os.stat(fp)
                    snap[os.path.relpath(fp, renders_dir)] = (st.st_mtime_ns, st.st_size)
                except OSError:
                    pass
    except OSError:
        pass
    return snap


def run_supervisor(job_id, agent, renders_dir, run_args, desc):
    status_path = os.path.join(renders_dir, f"{job_id}.status.json")
    done_path = os.path.join(renders_dir, f"{job_id}.done.json")
    log_path = os.path.join(renders_dir, f"{job_id}.log")

    before = snapshot_dir(renders_dir)
    started_at = datetime.now(timezone.utc).isoformat()
    t0 = time.monotonic()

    atomic_write_json(status_path, {
        "job_id": job_id,
        "agent": agent,
        "description": desc,
        "status": "RUNNING_OR_QUEUED",
        "log": log_path,
        "started_at": started_at,
    })

    with open(log_path, "a", encoding="utf-8") as log_fh:
        rc = subprocess.call(["/usr/local/bin/render-run"] + run_args, stdout=log_fh, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)

    duration = round(time.monotonic() - t0, 2)
    after = snapshot_dir(renders_dir)
    outputs = sorted([
        f"/render/{agent}/renders/{rel}"
        for rel, meta in after.items()
        if rel not in before or before[rel] != meta
    ])

    # 143 = cancelled while queued, 241 = running command ended by SIGTERM (see render-cancel)
    final_status = "completed" if rc == 0 else ("cancelled" if rc in (143, 241) else "failed")
    payload = {
        "job_id": job_id,
        "agent": agent,
        "description": desc,
        "status": final_status,
        "exit_code": rc,
        "duration_seconds": duration,
        "outputs": outputs,
        "log": log_path,
        "started_at": started_at,
        "completed_at": datetime.now(timezone.utc).isoformat(),
    }
    atomic_write_json(status_path, payload)
    atomic_write_json(done_path, payload)
    return 0


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--__supervise__":
        job_id = sys.argv[2]
        agent = sys.argv[3]
        renders_dir = sys.argv[4]
        desc = sys.argv[5]
        run_args = sys.argv[6:]
        return run_supervisor(job_id, agent, renders_dir, run_args, desc)

    eta = None
    desc = ""
    cmd = []
    i = 1
    while i < len(sys.argv):
        tok = sys.argv[i]
        if tok == "--":
            cmd = sys.argv[i + 1:]
            break
        elif tok == "--eta" and i + 1 < len(sys.argv):
            eta = sys.argv[i + 1]
            i += 2
        elif tok == "--desc" and i + 1 < len(sys.argv):
            desc = sys.argv[i + 1].strip()[:120]
            i += 2
        elif tok in ("-h", "--help"):
            print('Usage: render-submit [--eta 5m] [--desc "task"] -- <command...>')
            return 0
        else:
            cmd = sys.argv[i:]
            break

    if not cmd:
        print('ERROR: Usage: render-submit [--eta 5m] [--desc "task"] -- <command...>', file=sys.stderr)
        return 2

    if not desc:
        desc = os.path.basename(cmd[0])

    agent = pwd.getpwuid(os.getuid()).pw_name
    renders_dir = f"/render/{agent}/renders"
    os.makedirs(renders_dir, exist_ok=True)

    job_id = uuid.uuid4().hex[:8]
    status_path = os.path.join(renders_dir, f"{job_id}.status.json")
    done_path = os.path.join(renders_dir, f"{job_id}.done.json")
    log_path = os.path.join(renders_dir, f"{job_id}.log")

    pwr = read_power_state()
    init_status = "PAUSED_ON_BATTERY" if not pwr["on_ac_power"] else "QUEUED"
    atomic_write_json(status_path, {
        "job_id": job_id,
        "agent": agent,
        "description": desc,
        "status": init_status,
        "log": log_path,
        "done_file": done_path,
        "submitted_at": datetime.now(timezone.utc).isoformat(),
    })

    run_args = []
    if eta:
        run_args += ["--eta", eta]
    if desc:
        run_args += ["--desc", desc]
    run_args += ["--"] + cmd

    subprocess.Popen(
        ["/usr/local/bin/render-submit", "--__supervise__", job_id, agent, renders_dir, desc] + run_args,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )

    print(f"JOB_SUBMITTED job_id={job_id} status={init_status}")
    print(f"Log file:  {log_path}")
    print(f"Done file: {done_path}")
    if not pwr["on_ac_power"]:
        pct = f" ({pwr['battery_percent']}%)" if pwr["battery_percent"] is not None else ""
        print(
            f"[POWER-GUARD] PAUSED (ON BATTERY): Render rig is running on battery{pct}. "
            f"Blender/rendering cannot run on battery power — please ask the user to plug in the charger."
        )
    else:
        try:
            with open(ACTIVE_FILE, "r", encoding="utf-8") as fh:
                act = json.load(fh)
            print(f"Note: Rig is currently working for agent '{act.get('agent')}' ({act.get('description')}). Your job will start automatically in FIFO order.")
        except (OSError, ValueError, json.JSONDecodeError):
            pass
    print(f"Wait with: render-wait {job_id}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
