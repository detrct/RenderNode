#!/usr/bin/env python3
"""Report live render rig hardware specs and power status dynamically (no hardcoded values)."""

import json
import os
import shutil
import subprocess
import sys
import time

ACTIVE_FILE = "/var/lib/render-queue/active.json"
POWER_FILE = "/run/rig-power/power-state.json"
RENDER_DIR = "/render"


def get_cpu_info():
    model = "Unknown CPU"
    try:
        with open("/proc/cpuinfo", "r", encoding="utf-8", errors="ignore") as fh:
            for line in fh:
                if line.lower().startswith("model name") and ":" in line:
                    model = line.split(":", 1)[1].strip()
                    break
    except OSError:
        pass
    cores = os.cpu_count() or 0
    try:
        load_1m = round(os.getloadavg()[0], 2)
    except OSError:
        load_1m = None
    return {"model": model, "cores": cores, "load_1m": load_1m}


def get_ram_info():
    mem = {}
    try:
        with open("/proc/meminfo", "r", encoding="utf-8", errors="ignore") as fh:
            for line in fh:
                if ":" in line:
                    k, v = line.split(":", 1)
                    parts = v.strip().split()
                    if parts and parts[0].isdigit():
                        mem[k.strip()] = int(parts[0])
    except OSError:
        return {"total_gb": None, "available_gb": None, "used_gb": None}

    total_kb = mem.get("MemTotal")
    avail_kb = mem.get("MemAvailable", mem.get("MemFree"))
    if total_kb is None:
        return {"total_gb": None, "available_gb": None, "used_gb": None}
    total_gb = round(total_kb / (1024 * 1024), 2)
    avail_gb = round(avail_kb / (1024 * 1024), 2) if avail_kb is not None else None
    used_gb = round(total_gb - avail_gb, 2) if avail_gb is not None else None
    return {"total_gb": total_gb, "available_gb": avail_gb, "used_gb": used_gb}


def get_gpu_info():
    try:
        res = subprocess.run(
            [
                "nvidia-smi",
                "--query-gpu=name,memory.total,memory.free,memory.used,utilization.gpu,driver_version",
                "--format=csv,noheader,nounits",
            ],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if res.returncode != 0 or not res.stdout.strip():
            return []
        gpus = []
        for line in res.stdout.strip().splitlines():
            cols = [c.strip() for c in line.split(",")]
            if len(cols) >= 6:
                gpus.append({
                    "name": cols[0],
                    "vram_total_mb": int(cols[1]) if cols[1].isdigit() else cols[1],
                    "vram_free_mb": int(cols[2]) if cols[2].isdigit() else cols[2],
                    "vram_used_mb": int(cols[3]) if cols[3].isdigit() else cols[3],
                    "utilization_pct": int(cols[4]) if cols[4].isdigit() else cols[4],
                    "driver_version": cols[5],
                })
        return gpus
    except (OSError, subprocess.TimeoutExpired):
        return []


def get_disk_info():
    target = RENDER_DIR if os.path.exists(RENDER_DIR) else "/"
    try:
        usage = shutil.disk_usage(target)
        gib = 1024 ** 3
        return {
            "mount": RENDER_DIR,
            "total_gb": round(usage.total / gib, 2),
            "used_gb": round(usage.used / gib, 2),
            "available_gb": round(usage.free / gib, 2),
        }
    except OSError:
        return {"mount": RENDER_DIR, "total_gb": None, "used_gb": None, "available_gb": None}


def get_power_state():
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


def get_queue_state():
    try:
        with open(ACTIVE_FILE, "r", encoding="utf-8") as fh:
            info = json.load(fh)
        if is_pid_alive(int(info.get("pid", 0))):
            elapsed = max(0.0, time.time() - float(info.get("started_at", time.time())))
            eta = info.get("eta_seconds")
            rem = max(0.0, float(eta) - elapsed) if eta is not None else None
            return {
                "status": "PAUSED_ON_BATTERY" if info.get("power_paused") else "BUSY",
                "active_agent": info.get("agent"),
                "description": info.get("description"),
                "remaining_seconds": round(rem, 1) if rem is not None else None,
            }
    except (OSError, ValueError, json.JSONDecodeError):
        pass
    return {"status": "IDLE", "active_agent": None, "description": None, "remaining_seconds": None}


def get_blender_info():
    try:
        res = subprocess.run(
            ["/opt/blender/blender", "--version"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            first = res.stdout.strip().splitlines()[0].strip()
            return {"container": first, "native_win_bridge": "render-win (only if the rig owner enabled it)"}
    except (OSError, subprocess.TimeoutExpired):
        pass
    return {"container": "unknown", "native_win_bridge": "render-win"}


def main():
    as_json = "--json" in sys.argv[1:]
    data = {
        "cpu": get_cpu_info(),
        "ram": get_ram_info(),
        "gpus": get_gpu_info(),
        "disk": get_disk_info(),
        "blender": get_blender_info(),
        "power": get_power_state(),
        "queue": get_queue_state(),
    }

    if as_json:
        print(json.dumps(data, indent=2))
        return 0

    cpu = data["cpu"]
    ram = data["ram"]
    disk = data["disk"]
    pwr = data["power"]
    q = data["queue"]
    load_str = f" (load 1m: {cpu['load_1m']})" if cpu["load_1m"] is not None else ""

    print("=== Render Rig Hardware & Availability ===")
    print(f"Processor:  {cpu['model']} ({cpu['cores']} logical cores){load_str}")
    if ram["total_gb"] is not None:
        print(f"RAM:        {ram['available_gb']} GiB available / {ram['total_gb']} GiB total")
    else:
        print("RAM:        unavailable")

    if data["gpus"]:
        for i, g in enumerate(data["gpus"]):
            print(
                f"GPU {i}:      {g['name']} "
                f"({g['vram_free_mb']} MiB free / {g['vram_total_mb']} MiB VRAM, "
                f"util {g['utilization_pct']}%, driver {g['driver_version']})"
            )
    else:
        print("GPU:        None (CPU-only)")

    if disk["total_gb"] is not None:
        print(f"Disk (/render): {disk['available_gb']} GiB available / {disk['total_gb']} GiB total")
    else:
        print("Disk (/render): unavailable")

    bl = data.get("blender") or {}
    if bl.get("container"):
        print(f"Blender:    {bl['container']} (Docker) | {bl.get('native_win_bridge', 'render-win')}")

    pct_str = f" ({pwr['battery_percent']}%)" if pwr["battery_percent"] is not None else ""
    if pwr["on_ac_power"]:
        print(f"Power:      AC{pct_str}")
    else:
        print(f"Power:      ON BATTERY{pct_str} — renders paused, ask user to plug in!")

    if q["status"] == "PAUSED_ON_BATTERY":
        print(f"Queue:      PAUSED_ON_BATTERY (agent '{q['active_agent']}' - {q['description']})")
    elif q["status"] == "BUSY":
        rem = f"~{int(round(q['remaining_seconds']))}s left" if q["remaining_seconds"] is not None else "ETA unknown"
        print(f"Queue:      BUSY (agent '{q['active_agent']}' - {q['description']}, {rem})")
    else:
        print("Queue:      IDLE")
    return 0


if __name__ == "__main__":
    sys.exit(main())
