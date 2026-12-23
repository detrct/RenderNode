#!/usr/bin/env python3
"""Global FIFO single-job render/processing lock with ETA and battery safety pause."""

import errno
import fcntl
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

QUEUE_ROOT = "/var/lib/render-queue"
TICKETS_DIR = os.path.join(QUEUE_ROOT, "tickets")
LOCK_FILE = os.path.join(QUEUE_ROOT, "exec.lock")
ACTIVE_FILE = os.path.join(QUEUE_ROOT, "active.json")
POWER_FILE = "/run/rig-power/power-state.json"

DURATION_RE = re.compile(r"^\s*(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s?)?\s*$", re.I)

BLENDER_META_FLAGS = {"-v", "--version", "-h", "--help"}
FFMPEG_META_FLAGS = {
    "-version", "-h", "-help", "--help", "-formats", "-codecs", "-encoders",
    "-decoders", "-devices", "-hwaccels", "-filters", "-pix_fmts", "-bsfs",
    "-protocols", "-layouts", "-buildconf", "-license",
}


def read_power_state():
    """Return live host power state dict (defaults to AC if file missing)."""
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


def format_battery_message(pwr, mid_render=False):
    pct = pwr.get("battery_percent")
    pct_str = f" ({pct}%)" if pct is not None else ""
    if mid_render:
        return (
            f"[POWER-GUARD] PAUSED (ON BATTERY): Render rig switched to battery{pct_str}. "
            f"Render safely paused — please ask the user to plug in the charger."
        )
    return (
        f"[POWER-GUARD] PAUSED (ON BATTERY): Render rig is running on battery{pct_str}. "
        f"Blender/rendering cannot run on battery power — please ask the user to plug in the charger."
    )


def parse_duration(text):
    if not text:
        return None
    s = text.strip().lower()
    if s.isdigit():
        return max(1, int(s))
    m = DURATION_RE.match(s)
    if not m or not any(m.groups()):
        raise ValueError(f"Invalid duration '{text}'. Use formats like 90s, 5m, 1h10m.")
    h = int(m.group(1) or 0)
    mi = int(m.group(2) or 0)
    sec = int(m.group(3) or 0)
    total = h * 3600 + mi * 60 + sec
    return max(1, total)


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


def get_parent_pid(pid):
    try:
        with open(f"/proc/{pid}/stat", "r", encoding="utf-8") as fh:
            data = fh.read()
        end_comm = data.rfind(")")
        if end_comm == -1:
            return 0
        fields = data[end_comm + 2:].split()
        return int(fields[1])
    except (OSError, ValueError, IndexError):
        return 0


def is_descendant_of(target_pid):
    if not target_pid or target_pid <= 0:
        return False
    pid = os.getpid()
    seen = set()
    while pid > 1 and pid not in seen:
        if pid == target_pid:
            return True
        seen.add(pid)
        pid = get_parent_pid(pid)
    return False


def read_active():
    try:
        with open(ACTIVE_FILE, "r", encoding="utf-8") as fh:
            info = json.load(fh)
        if not isinstance(info, dict):
            return None
        if not is_pid_alive(int(info.get("pid", 0))):
            return None
        return info
    except (OSError, ValueError, json.JSONDecodeError):
        return None


def write_active(payload):
    tmp_active = ACTIVE_FILE + f".{os.getpid()}.tmp"
    with open(tmp_active, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2)
    os.chmod(tmp_active, 0o644)
    os.replace(tmp_active, ACTIVE_FILE)


def list_live_tickets():
    entries = []
    try:
        names = sorted(os.listdir(TICKETS_DIR))
    except OSError:
        return entries
    for name in names:
        if not name.endswith(".json"):
            continue
        parts = name[:-5].split("_")
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[1])
        except ValueError:
            continue
        if not is_pid_alive(pid):
            continue
        entries.append(name)
    return entries


def is_metadata_only(cmd):
    if not cmd:
        return True
    exe = os.path.basename(cmd[0])
    args = cmd[1:]
    if exe == "blender":
        return any(a in BLENDER_META_FLAGS for a in args)
    if exe == "ffmpeg":
        return (not args) or any(a in FFMPEG_META_FLAGS for a in args)
    return False


def format_busy_message(active):
    now = time.time()
    agent = active.get("agent", "unknown")
    desc = active.get("description", "render/processing")
    started = float(active.get("started_at", now))
    eta_sec = active.get("eta_seconds")
    elapsed = max(0.0, now - started)

    if active.get("power_paused"):
        pct = active.get("battery_percent")
        pct_str = f" ({pct}%)" if pct is not None else ""
        return (
            f"[RENDER-QUEUE] RIG PAUSED ON BATTERY{pct_str}: Agent '{agent}' ({desc}) is paused "
            f"waiting for AC power — please ask the user to plug in the charger."
        )

    if eta_sec is not None:
        remaining = max(0.0, float(eta_sec) - elapsed)
        rem_str = f"~{fmt_duration(remaining)}" if remaining > 0 else "shortly (running past initial ETA)"
        return (
            f"[RENDER-QUEUE] RIG BUSY: Agent '{agent}' is currently working ({desc}) "
            f"and should complete within {rem_str} "
            f"(elapsed {fmt_duration(elapsed)}, est. total {fmt_duration(eta_sec)})."
        )
    return (
        f"[RENDER-QUEUE] RIG BUSY: Agent '{agent}' is currently working ({desc}) "
        f"(elapsed {fmt_duration(elapsed)}, no ETA provided)."
    )


def parse_cli(argv):
    eta_seconds = None
    desc = ""
    no_wait = False
    poll = 15
    auto_mode = False

    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok == "--":
            cmd = argv[i + 1:]
            break
        elif tok == "--eta" and i + 1 < len(argv):
            eta_seconds = parse_duration(argv[i + 1])
            i += 2
        elif tok == "--desc" and i + 1 < len(argv):
            desc = argv[i + 1].strip()[:120]
            i += 2
        elif tok == "--poll" and i + 1 < len(argv):
            poll = max(1, min(120, int(argv[i + 1])))
            i += 2
        elif tok == "--no-wait":
            no_wait = True
            i += 1
        elif tok == "--auto":
            auto_mode = True
            i += 1
        elif tok in ("-h", "--help"):
            print(
                "Usage: render-run [--eta 5m|300s|1h10m] [--desc \"task\"] "
                "[--no-wait] [--poll 15] -- <command...>"
            )
            sys.exit(0)
        else:
            cmd = argv[i:]
            break
    else:
        cmd = []

    if not cmd:
        print("ERROR: No command provided. Usage: render-run [options] -- <command...>", file=sys.stderr)
        sys.exit(2)

    if not desc:
        desc = os.path.basename(cmd[0])

    return eta_seconds, desc, no_wait, poll, auto_mode, cmd


def main():
    try:
        eta_seconds, desc, no_wait, poll, auto_mode, cmd = parse_cli(sys.argv[1:])
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(2)

    # Metadata queries (e.g., blender --version, ffmpeg -codecs) never block or wait
    if auto_mode and is_metadata_only(cmd):
        os.execv(cmd[0], cmd)

    # Allow nested calls (e.g., python pipeline invoking blender/ffmpeg) without deadlocking
    active_now = read_active()
    if active_now and is_descendant_of(int(active_now.get("pid", 0))):
        os.execv(cmd[0], cmd)

    agent = pwd.getpwuid(os.getuid()).pw_name
    job_id = uuid.uuid4().hex[:8]
    ticket_name = f"{time.time_ns():020d}_{os.getpid()}_{agent}_{job_id}.json"
    ticket_path = os.path.join(TICKETS_DIR, ticket_name)

    def remove_ticket():
        try:
            os.remove(ticket_path)
        except OSError:
            pass

    ticket_data = {
        "job_id": job_id,
        "agent": agent,
        "pid": os.getpid(),
        "description": desc,
        "eta_seconds": eta_seconds,
        "queued_at": datetime.now(timezone.utc).isoformat(),
    }

    try:
        with open(ticket_path, "w", encoding="utf-8") as fh:
            json.dump(ticket_data, fh)
        os.chmod(ticket_path, 0o644)
    except OSError as exc:
        print(f"ERROR: Unable to create render queue ticket in {TICKETS_DIR}: {exc}", file=sys.stderr)
        sys.exit(1)

    lock_fd = None
    announced = False
    battery_announced = False
    last_update = 0.0

    def handle_sig(signum, _frame):
        remove_ticket()
        sys.exit(128 + signum)

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    try:
        lock_fd = os.open(LOCK_FILE, os.O_RDWR)
        while True:
            # Pre-start battery safety check (never start renders on battery!)
            pwr = read_power_state()
            if not pwr["on_ac_power"]:
                now = time.monotonic()
                if not battery_announced or (now - last_update) >= poll:
                    print(format_battery_message(pwr, mid_render=False), file=sys.stderr, flush=True)
                    battery_announced = True
                    last_update = now
                if no_wait:
                    remove_ticket()
                    sys.exit(76)
                time.sleep(1.0)
                continue
            elif battery_announced:
                print("[POWER-GUARD] AC power restored — proceeding to render queue.", file=sys.stderr, flush=True)
                battery_announced = False

            live = list_live_tickets()
            is_first = (not live) or (live[0] == ticket_name)

            acquired = False
            if is_first:
                try:
                    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    acquired = True
                except OSError as exc:
                    if exc.errno not in (errno.EAGAIN, errno.EACCES):
                        raise

            if acquired:
                # Re-check power immediately after acquiring lock
                pwr2 = read_power_state()
                if not pwr2["on_ac_power"]:
                    fcntl.flock(lock_fd, fcntl.LOCK_UN)
                    continue
                break

            active = read_active()
            try:
                pos = live.index(ticket_name) + 1
            except ValueError:
                pos = 1

            now = time.monotonic()
            if not announced or (now - last_update) >= poll:
                if active:
                    print(format_busy_message(active), file=sys.stderr, flush=True)
                else:
                    print(
                        f"[RENDER-QUEUE] RIG BUSY: Waiting for queued job ahead of you (position #{pos}).",
                        file=sys.stderr,
                        flush=True,
                    )
                if no_wait:
                    remove_ticket()
                    sys.exit(75)
                if not announced:
                    print(
                        f"[RENDER-QUEUE] Queued as #{pos} (ticket {job_id}). Waiting for turn...",
                        file=sys.stderr,
                        flush=True,
                    )
                    announced = True
                last_update = now

            time.sleep(0.5)

        if announced:
            print(f"[RENDER-QUEUE] Your turn! Starting job {job_id} ({desc}) for '{agent}'.", file=sys.stderr, flush=True)

        started_ts = time.time()
        active_payload = {
            "agent": agent,
            "pid": os.getpid(),
            "job_id": job_id,
            "description": desc,
            "started_at": started_ts,
            "eta_seconds": eta_seconds,
            "expected_end": (started_ts + eta_seconds) if eta_seconds is not None else None,
            "power_paused": False,
            "battery_percent": read_power_state().get("battery_percent"),
        }
        write_active(active_payload)

        # Spawn in its own process group so SIGSTOP/SIGCONT/SIGTERM hit Blender + subprocesses cleanly
        proc = subprocess.Popen(cmd, start_new_session=True)
        paused = False
        last_pause_notice = 0.0

        def forward_sig(signum, _frame):
            nonlocal paused
            try:
                if paused:
                    os.killpg(proc.pid, signal.SIGCONT)
                    paused = False
                os.killpg(proc.pid, signum)
            except OSError:
                pass

        signal.signal(signal.SIGINT, forward_sig)
        signal.signal(signal.SIGTERM, forward_sig)

        while True:
            rc = proc.poll()
            if rc is not None:
                return rc

            pwr = read_power_state()
            now = time.monotonic()
            if not pwr["on_ac_power"]:
                if not paused:
                    try:
                        os.killpg(proc.pid, signal.SIGSTOP)
                    except OSError:
                        pass
                    paused = True
                    active_payload["power_paused"] = True
                    active_payload["battery_percent"] = pwr.get("battery_percent")
                    write_active(active_payload)
                    print(format_battery_message(pwr, mid_render=True), file=sys.stderr, flush=True)
                    last_pause_notice = now
                elif (now - last_pause_notice) >= poll:
                    print(format_battery_message(pwr, mid_render=True), file=sys.stderr, flush=True)
                    last_pause_notice = now
            else:
                if paused:
                    try:
                        os.killpg(proc.pid, signal.SIGCONT)
                    except OSError:
                        pass
                    paused = False
                    active_payload["power_paused"] = False
                    active_payload["battery_percent"] = pwr.get("battery_percent")
                    write_active(active_payload)
                    print("[POWER-GUARD] AC power restored — resuming render.", file=sys.stderr, flush=True)

            time.sleep(1.0)
    finally:
        try:
            with open(ACTIVE_FILE, "r", encoding="utf-8") as fh:
                cur = json.load(fh)
            if cur.get("pid") == os.getpid():
                os.remove(ACTIVE_FILE)
        except (OSError, ValueError, json.JSONDecodeError):
            pass
        remove_ticket()
        if lock_fd is not None:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                os.close(lock_fd)
            except OSError:
                pass


if __name__ == "__main__":
    sys.exit(main())
