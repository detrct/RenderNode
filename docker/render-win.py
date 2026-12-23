#!/usr/bin/env python3
"""Submit a native Windows Blender render job (off unless the rig owner enables it)."""

import json
import os
import pwd
import re
import signal
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone

SPOOL_ROOT = "/var/spool/install-requests"
POWER_FILE = "/run/rig-power/power-state.json"
ACTIVE_FILE = "/var/lib/render-queue/active.json"

BLEND_RE = re.compile(r"^[A-Za-z0-9._/-]{1,180}\.blend$")
OUT_RE = re.compile(r"^[A-Za-z0-9._/#-]{1,180}$")
FORMATS = {"PNG", "JPEG", "OPEN_EXR", "WEBP", "FFMPEG"}
BACKENDS = {"VULKAN", "OPENGL"}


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


def normalize_agent_rel(raw_path, agent):
    p = raw_path.strip().replace("\\", "/")
    prefix = f"/render/{agent}/"
    if p.startswith(prefix):
        p = p[len(prefix):]
    while p.startswith("./"):
        p = p[2:]
    return p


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


def map_engine(raw):
    s = raw.strip().upper()
    if s in ("EEVEE", "BLENDER_EEVEE", "BLENDER_EEVEE_NEXT", "EEVEE_NEXT"):
        return "BLENDER_EEVEE"
    if s == "CYCLES":
        return "CYCLES"
    raise ValueError(f"Unsupported engine '{raw}'. Use 'eevee' or 'cycles'.")


def parse_args(argv):
    opts = {
        "blend": None,
        "output": None,
        "engine": "BLENDER_EEVEE",
        "frame": None,
        "start": None,
        "end": None,
        "format": None,
        "gpu_backend": None,
        "eta": None,
        "desc": "",
        "wait": False,
    }
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok in ("-h", "--help"):
            print(
                "Usage: render-win --blend projects/scene.blend --output renders/out_#### "
                "[--engine eevee|cycles] [--frame N | --start S --end E] "
                "[--format PNG|JPEG|OPEN_EXR|WEBP|FFMPEG] [--gpu-backend vulkan|opengl] "
                "[--eta 5m] [--desc \"text\"] [--wait]"
            )
            sys.exit(0)
        elif tok == "--blend" and i + 1 < len(argv):
            opts["blend"] = argv[i + 1]
            i += 2
        elif tok == "--output" and i + 1 < len(argv):
            opts["output"] = argv[i + 1]
            i += 2
        elif tok == "--engine" and i + 1 < len(argv):
            opts["engine"] = map_engine(argv[i + 1])
            i += 2
        elif tok == "--frame" and i + 1 < len(argv):
            opts["frame"] = int(argv[i + 1])
            i += 2
        elif tok == "--start" and i + 1 < len(argv):
            opts["start"] = int(argv[i + 1])
            i += 2
        elif tok == "--end" and i + 1 < len(argv):
            opts["end"] = int(argv[i + 1])
            i += 2
        elif tok == "--format" and i + 1 < len(argv):
            fmt = argv[i + 1].strip().upper()
            if fmt not in FORMATS:
                raise ValueError(f"Unsupported format '{fmt}'. Choose from: {', '.join(sorted(FORMATS))}")
            opts["format"] = fmt
            i += 2
        elif tok == "--gpu-backend" and i + 1 < len(argv):
            be = argv[i + 1].strip().upper()
            if be not in BACKENDS:
                raise ValueError(f"Unsupported --gpu-backend '{be}'. Use 'vulkan' or 'opengl'.")
            opts["gpu_backend"] = be
            i += 2
        elif tok == "--eta" and i + 1 < len(argv):
            opts["eta"] = argv[i + 1].strip()
            i += 2
        elif tok == "--desc" and i + 1 < len(argv):
            opts["desc"] = argv[i + 1].strip()[:120]
            i += 2
        elif tok == "--wait":
            opts["wait"] = True
            i += 1
        else:
            raise ValueError(f"Unknown or incomplete argument: {tok}")

    if not opts["blend"] or not opts["output"]:
        raise ValueError("Both --blend and --output are required.")

    if opts["frame"] is not None and (opts["start"] is not None or opts["end"] is not None):
        raise ValueError("Use either --frame OR --start/--end, not both.")
    if opts["frame"] is not None:
        if not (0 <= opts["frame"] <= 1000000):
            raise ValueError("--frame must be between 0 and 1000000.")
    elif opts["start"] is not None or opts["end"] is not None:
        if opts["start"] is None or opts["end"] is None:
            raise ValueError("Specify both --start and --end for an animation range.")
        if not (0 <= opts["start"] <= opts["end"] <= 1000000):
            raise ValueError("Invalid frame range: must satisfy 0 <= start <= end <= 1000000.")
    else:
        opts["frame"] = 1

    return opts


def wait_for_host_result(job_id, agent, payload, renders_dir):
    spool_dir = os.path.join(SPOOL_ROOT, agent)
    os.makedirs(spool_dir, exist_ok=True)
    req_path = os.path.join(spool_dir, f"{job_id}.winrender.json")
    res_path = os.path.join(spool_dir, f"{job_id}.winrender.result.json")
    status_path = os.path.join(renders_dir, f"{job_id}.status.json")
    done_path = os.path.join(renders_dir, f"{job_id}.done.json")
    log_path = os.path.join(renders_dir, f"{job_id}.log")

    before = snapshot_dir(renders_dir)
    started_at = datetime.now(timezone.utc).isoformat()
    t0 = time.monotonic()

    atomic_write_json(status_path, {
        "job_id": job_id,
        "agent": agent,
        "description": payload["description"],
        "engine": payload["engine"],
        "backend": "native-windows-blender",
        "status": "RUNNING_WINDOWS_GPU",
        "log": log_path,
        "started_at": started_at,
    })

    # Submit to host console ONLY AFTER render-run acquired global lock and verified AC power
    # Removing the request file tells the host console to stop this render.
    def cancel(signum, _frame):
        try:
            os.remove(req_path)
        except OSError:
            pass
        sys.exit(128 + signum)

    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)
    atomic_write_json(req_path, payload)

    rc = 124
    host_error = None
    deadline = time.monotonic() + 86400
    while time.monotonic() < deadline:
        if os.path.exists(res_path):
            try:
                with open(res_path, "r", encoding="utf-8-sig") as fh:
                    res = json.load(fh)
                rc = int(res.get("exit_code", 1))
                host_error = res.get("error")
            except (OSError, ValueError, json.JSONDecodeError):
                time.sleep(0.5)
                continue
            try:
                os.remove(res_path)
            except OSError:
                pass
            break
        time.sleep(1.0)

    if host_error:
        print(f"[WIN-RENDER] {host_error}", file=sys.stderr, flush=True)

    duration = round(time.monotonic() - t0, 2)
    after = snapshot_dir(renders_dir)
    outputs = sorted([
        f"/render/{agent}/renders/{rel}"
        for rel, meta in after.items()
        if rel not in before or before[rel] != meta
    ])

    final_status = "completed" if rc == 0 else "failed"
    done_payload = {
        "job_id": job_id,
        "agent": agent,
        "description": payload["description"],
        "engine": payload["engine"],
        "backend": "native-windows-blender",
        "status": final_status,
        "exit_code": rc,
        "duration_seconds": duration,
        "outputs": outputs,
        "log": log_path,
        "started_at": started_at,
        "completed_at": datetime.now(timezone.utc).isoformat(),
    }
    if host_error:
        done_payload["error"] = host_error
    atomic_write_json(status_path, done_payload)
    atomic_write_json(done_path, done_payload)
    return rc


def run_supervisor(job_id, agent, payload_json, eta, desc):
    renders_dir = f"/render/{agent}/renders"
    log_path = os.path.join(renders_dir, f"{job_id}.log")
    run_cmd = ["/usr/local/bin/render-run"]
    if eta:
        run_cmd += ["--eta", eta]
    run_cmd += ["--desc", desc, "--", "/usr/local/bin/render-win", "--__exec__", job_id, agent, payload_json]
    with open(log_path, "a", encoding="utf-8") as log_fh:
        rc = subprocess.call(run_cmd, stdout=log_fh, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)

    # Cancelled or failed before the host answered: still write .done.json so render-wait returns.
    done_path = os.path.join(renders_dir, f"{job_id}.done.json")
    if not os.path.exists(done_path):
        payload = {
            "job_id": job_id,
            "agent": agent,
            "description": desc,
            "status": "cancelled" if rc in (143, 241) else "failed",
            "exit_code": rc or 1,
            "duration_seconds": 0,
            "outputs": [],
            "log": log_path,
            "completed_at": datetime.now(timezone.utc).isoformat(),
        }
        atomic_write_json(os.path.join(renders_dir, f"{job_id}.status.json"), payload)
        atomic_write_json(done_path, payload)
    return 0


def main():
    if len(sys.argv) >= 5 and sys.argv[1] == "--__exec__":
        job_id = sys.argv[2]
        agent = sys.argv[3]
        payload = json.loads(sys.argv[4])
        renders_dir = f"/render/{agent}/renders"
        return wait_for_host_result(job_id, agent, payload, renders_dir)

    if len(sys.argv) >= 6 and sys.argv[1] == "--__supervise__":
        return run_supervisor(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] or None, sys.argv[6])

    agent = pwd.getpwuid(os.getuid()).pw_name
    own_root = os.path.realpath(f"/render/{agent}")
    renders_dir = os.path.join(own_root, "renders")
    os.makedirs(renders_dir, exist_ok=True)

    try:
        opts = parse_args(sys.argv[1:])
        blend_rel = normalize_agent_rel(opts["blend"], agent)
        out_rel = normalize_agent_rel(opts["output"], agent)

        if not BLEND_RE.match(blend_rel) or blend_rel.startswith("/") or ".." in blend_rel.split("/"):
            raise ValueError(f"Invalid --blend path (must be inside /render/{agent}/): {opts['blend']}")
        blend_abs = os.path.realpath(os.path.join(own_root, blend_rel))
        if not (blend_abs.startswith(own_root + os.sep) and os.path.isfile(blend_abs)):
            raise ValueError(f"Blend file not found inside /render/{agent}/: {blend_rel}")

        if not OUT_RE.match(out_rel) or out_rel.startswith("/") or ".." in out_rel.split("/") or not out_rel.startswith("renders/"):
            raise ValueError(f"Invalid --output path (must be under renders/ inside /render/{agent}/): {opts['output']}")
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    job_id = uuid.uuid4().hex[:8]
    desc = opts["desc"] or f"win-{opts['engine'].lower()}:{os.path.basename(blend_rel)}"
    log_rel = f"renders/{job_id}.log"
    log_path = f"/render/{agent}/{log_rel}"
    done_path = f"/render/{agent}/renders/{job_id}.done.json"
    status_path = f"/render/{agent}/renders/{job_id}.status.json"

    payload = {
        "id": job_id,
        "agent": agent,
        "blend": blend_rel,
        "output": out_rel,
        "engine": opts["engine"],
        "frame": opts["frame"],
        "start": opts["start"],
        "end": opts["end"],
        "format": opts["format"],
        "gpu_backend": opts["gpu_backend"],
        "log_rel": log_rel,
        "description": desc,
        "submitted_at": datetime.now(timezone.utc).isoformat(),
    }

    pwr = read_power_state()
    init_status = "PAUSED_ON_BATTERY" if not pwr["on_ac_power"] else "QUEUED"
    atomic_write_json(status_path, {
        "job_id": job_id,
        "agent": agent,
        "description": desc,
        "engine": opts["engine"],
        "backend": "native-windows-blender",
        "status": init_status,
        "log": log_path,
        "done_file": done_path,
        "submitted_at": payload["submitted_at"],
    })

    subprocess.Popen(
        [
            "/usr/local/bin/render-win",
            "--__supervise__",
            job_id,
            agent,
            json.dumps(payload),
            opts["eta"] or "",
            desc,
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )

    print(f"JOB_SUBMITTED job_id={job_id} engine={opts['engine']} backend=native-windows-blender status={init_status}")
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

    if opts["wait"]:
        return subprocess.call(["/usr/local/bin/render-wait", job_id])
    return 0


if __name__ == "__main__":
    sys.exit(main())
