#!/usr/bin/env python3
"""Show current render rig lock status, battery safety state, ETA, and waiting queue."""

import json
import os
import sys
import time

QUEUE_ROOT = "/var/lib/render-queue"
TICKETS_DIR = os.path.join(QUEUE_ROOT, "tickets")
ACTIVE_FILE = os.path.join(QUEUE_ROOT, "active.json")
POWER_FILE = "/run/rig-power/power-state.json"


def read_power_state():
    try:
        with open(POWER_FILE, "r", encoding="utf-8-sig") as fh:
            info = json.load(fh)
        if not isinstance(info, dict):
            return {"on_ac_power": True, "battery_percent": None, "power_line_status": "Unknown"}
        return {
            "on_ac_power": bool(info.get("on_ac_power", True)),
            "battery_percent": info.get("battery_percent"),
            "power_line_status": str(info.get("power_line_status", "Unknown")),
        }
    except (OSError, ValueError, json.JSONDecodeError):
        return {"on_ac_power": True, "battery_percent": None, "power_line_status": "Unknown"}


def is_pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def fmt_duration(seconds):
    if seconds is None:
        return "unknown"
    s = max(0, int(round(seconds)))
    if s < 60:
        return f"{s}s"
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    if h > 0:
        return f"{h}h {m}m" if sec == 0 else f"{h}h {m}m {sec}s"
    return f"{m}m" if sec == 0 else f"{m}m {sec}s"


def main():
    as_json = "--json" in sys.argv[1:]
    now = time.time()
    pwr = read_power_state()

    active = None
    try:
        with open(ACTIVE_FILE, "r", encoding="utf-8") as fh:
            info = json.load(fh)
        if is_pid_alive(int(info.get("pid", 0))):
            elapsed = max(0.0, now - float(info.get("started_at", now)))
            eta = info.get("eta_seconds")
            remaining = max(0.0, float(eta) - elapsed) if eta is not None else None
            active = {
                "agent": info.get("agent"),
                "job_id": info.get("job_id"),
                "description": info.get("description"),
                "elapsed_seconds": round(elapsed, 1),
                "eta_seconds": eta,
                "remaining_seconds": round(remaining, 1) if remaining is not None else None,
                "power_paused": bool(info.get("power_paused", False)),
            }
    except (OSError, ValueError, json.JSONDecodeError):
        active = None

    waiting = []
    try:
        for name in sorted(os.listdir(TICKETS_DIR)):
            if not name.endswith(".json"):
                continue
            path = os.path.join(TICKETS_DIR, name)
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    t = json.load(fh)
                if not is_pid_alive(int(t.get("pid", 0))):
                    continue
                if active and t.get("job_id") == active.get("job_id"):
                    continue
                waiting.append({
                    "agent": t.get("agent"),
                    "job_id": t.get("job_id"),
                    "description": t.get("description"),
                    "eta_seconds": t.get("eta_seconds"),
                })
            except (OSError, ValueError, json.JSONDecodeError):
                continue
    except OSError:
        pass

    if not pwr["on_ac_power"]:
        status = "PAUSED_ON_BATTERY"
    elif active and active["power_paused"]:
        status = "PAUSED_ON_BATTERY"
    elif active:
        status = "BUSY"
    else:
        status = "IDLE"

    if as_json:
        print(json.dumps({"status": status, "power": pwr, "active": active, "waiting": waiting}, indent=2))
        return 0

    pct_str = f" ({pwr['battery_percent']}%)" if pwr["battery_percent"] is not None else ""
    if not pwr["on_ac_power"]:
        print(f"Power:        ON BATTERY{pct_str} — Blender/rendering paused! Please ask user to plug in.")
    else:
        print(f"Power:        AC{pct_str}")

    if status == "PAUSED_ON_BATTERY" and not active:
        print("STATUS: PAUSED_ON_BATTERY (waiting for AC power before starting renders)")
    elif status == "PAUSED_ON_BATTERY" and active:
        print(
            f"STATUS: PAUSED_ON_BATTERY\n"
            f"Active Agent: {active['agent']} (paused safely)\n"
            f"Job:          {active['description']} (id: {active['job_id']})\n"
            f"Action:       Please ask the user to plug in the charger to resume."
        )
    elif not active:
        print("STATUS: IDLE (ready for rendering/processing)")
    else:
        rem = fmt_duration(active["remaining_seconds"]) if active["remaining_seconds"] is not None else "unknown"
        eta_str = fmt_duration(active["eta_seconds"])
        print(
            f"STATUS: BUSY\n"
            f"Active Agent: {active['agent']}\n"
            f"Job:          {active['description']} (id: {active['job_id']})\n"
            f"Elapsed:      {fmt_duration(active['elapsed_seconds'])} / est. {eta_str}\n"
            f"Est. Left:    {rem}"
        )

    if waiting:
        print(f"Queue ({len(waiting)} waiting):")
        for idx, item in enumerate(waiting, 1):
            print(f"  #{idx} {item['agent']} - {item['description']} (id: {item['job_id']}, eta: {fmt_duration(item['eta_seconds'])})")
    else:
        print("Queue: empty")
    return 0


if __name__ == "__main__":
    sys.exit(main())
