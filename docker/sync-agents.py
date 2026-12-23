#!/usr/bin/env python3
"""Synchronize Linux users, groups, workspaces, and folder grants from agents.json."""

import grp
import json
import os
import pwd
import re
import subprocess
import sys

REGISTRY_PATH = "/etc/render-node/agents.json"
RENDER_ROOT = "/render"
SPOOL_ROOT = "/var/spool/install-requests"
QUEUE_ROOT = "/var/lib/render-queue"
TICKETS_DIR = os.path.join(QUEUE_ROOT, "tickets")
LOCK_FILE = os.path.join(QUEUE_ROOT, "exec.lock")
RENDER_AGENTS_GROUP = "render_agents"
RENDER_AGENTS_GID = 3000

NAME_RE = re.compile(r"^[a-z][a-z0-9_-]{1,23}$")
RESERVED_NAMES = {
    "root", "daemon", "bin", "sys", "sync", "games", "man", "lp", "mail",
    "news", "uucp", "proxy", "www-data", "backup", "list", "irc", "nobody",
    "sshd", "ubuntu", "renderuser", "render_agents", "admin", "all",
}


def run(cmd, check=True):
    return subprocess.run(cmd, check=check, capture_output=True, text=True)


def ensure_group(name, gid=None):
    try:
        info = grp.getgrnam(name)
        if gid is not None and info.gr_gid != gid:
            run(["groupmod", "-g", str(gid), name])
        return
    except KeyError:
        pass
    cmd = ["groupadd"]
    if gid is not None:
        cmd += ["-g", str(gid)]
    cmd.append(name)
    run(cmd)


def ensure_user(name, uid, gid, home_dir):
    try:
        pw = pwd.getpwnam(name)
        if pw.pw_uid != uid or pw.pw_gid != gid:
            run(["usermod", "-u", str(uid), "-g", str(gid), name])
    except KeyError:
        run([
            "useradd", "-m",
            "-u", str(uid),
            "-g", str(gid),
            "-d", home_dir,
            "-s", "/bin/bash",
            name,
        ])
        # '*' disables password login while allowing SSH public-key login with UsePAM no
        run(["usermod", "-p", "*", name], check=False)


def write_agent_shell_rc(agent_name, home_dir, umask_val):
    rc_block = (
        f"\n# --- render-node agent config ---\n"
        f"umask {umask_val}\n"
        f'export PATH="/render/{agent_name}/skills/bin:$PATH"\n'
        f'export PYTHONPATH="/render/{agent_name}/skills${{PYTHONPATH:+:$PYTHONPATH}}"\n'
        f'export RENDER_AGENT="{agent_name}"\n'
        f'export RENDER_HOME="/render/{agent_name}"\n'
        f'cd "/render/{agent_name}" 2>/dev/null || true\n'
        f"# --- end render-node agent config ---\n"
    )
    marker = "# --- render-node agent config ---"
    end_marker = "# --- end render-node agent config ---"
    for fname in (".bashrc", ".profile"):
        path = os.path.join(home_dir, fname)
        existing = ""
        if os.path.exists(path):
            with open(path, "r", encoding="utf-8", errors="ignore") as fh:
                existing = fh.read()
        if marker in existing and end_marker in existing:
            start = existing.index(marker)
            end = existing.index(end_marker) + len(end_marker)
            updated = existing[:start].rstrip() + "\n" + rc_block + existing[end:].lstrip()
        else:
            updated = existing.rstrip() + "\n" + rc_block
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(updated)
        pw = pwd.getpwnam(agent_name)
        os.chown(path, pw.pw_uid, pw.pw_gid)
        os.chmod(path, 0o644)


def load_registry():
    if not os.path.exists(REGISTRY_PATH):
        return {"agents": [], "grants": []}
    with open(REGISTRY_PATH, "r", encoding="utf-8-sig") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise ValueError("agents.json must be a JSON object")
    agents = data.get("agents") or []
    grants = data.get("grants") or []
    return {"agents": agents, "grants": grants}


def apply_tree_perms(base_dir, uid, share_gid, mode):
    """Apply ownership and permissions strictly across an agent workspace."""
    for root, dirs, files in os.walk(base_dir):
        try:
            os.chown(root, uid, share_gid)
        except OSError:
            pass
        for f in files:
            fp = os.path.join(root, f)
            if os.path.islink(fp):
                continue
            try:
                os.chown(fp, uid, share_gid)
                st = os.stat(fp)
                if mode == "none":
                    os.chmod(fp, st.st_mode & 0o700)
                elif mode == "ro":
                    new_m = (st.st_mode & 0o700) | ((st.st_mode & 0o500) >> 3)
                    os.chmod(fp, new_m)
                elif mode == "rw":
                    new_m = (st.st_mode & 0o700) | ((st.st_mode & 0o700) >> 3)
                    os.chmod(fp, new_m)
            except OSError:
                pass
        try:
            if mode == "none":
                os.chmod(root, 0o700)
            elif mode == "ro":
                os.chmod(root, 0o2750)
            elif mode == "rw":
                os.chmod(root, 0o2770)
        except OSError:
            pass


def main():
    ensure_group(RENDER_AGENTS_GROUP, RENDER_AGENTS_GID)

    # Lock top-level /render and spool root to traversal-only (0711)
    os.makedirs(RENDER_ROOT, exist_ok=True)
    os.chown(RENDER_ROOT, 0, 0)
    os.chmod(RENDER_ROOT, 0o711)

    os.makedirs(SPOOL_ROOT, exist_ok=True)
    os.chown(SPOOL_ROOT, 0, 0)
    os.chmod(SPOOL_ROOT, 0o711)

    # Setup global render queue directory
    os.makedirs(TICKETS_DIR, exist_ok=True)
    os.chown(QUEUE_ROOT, 0, RENDER_AGENTS_GID)
    os.chmod(QUEUE_ROOT, 0o770)
    os.chown(TICKETS_DIR, 0, RENDER_AGENTS_GID)
    os.chmod(TICKETS_DIR, 0o1770)
    if not os.path.exists(LOCK_FILE):
        with open(LOCK_FILE, "a", encoding="utf-8"):
            pass
    os.chown(LOCK_FILE, 0, RENDER_AGENTS_GID)
    os.chmod(LOCK_FILE, 0o660)

    reg = load_registry()
    desired_names = {
        str(e.get("name", "")).strip()
        for e in reg["agents"]
        if NAME_RE.match(str(e.get("name", "")).strip()) and str(e.get("name", "")).strip() not in RESERVED_NAMES
    }
    desired_share_groups = {f"share_{n}" for n in desired_names}

    # Remove stale users in render_agents and orphaned share_* groups first so UIDs/GIDs can be recycled cleanly
    try:
        rg = grp.getgrnam(RENDER_AGENTS_GROUP)
        for member in list(rg.gr_mem):
            if member not in desired_names:
                run(["userdel", "-r", member], check=False)
    except KeyError:
        pass
    for g in list(grp.getgrall()):
        if g.gr_name.startswith("share_") and g.gr_name not in desired_share_groups:
            run(["groupdel", g.gr_name], check=False)

    valid_agents = {}

    for entry in reg["agents"]:
        name = str(entry.get("name", "")).strip()
        if not NAME_RE.match(name) or name in RESERVED_NAMES:
            print(f"SKIP invalid agent name: {name}", file=sys.stderr)
            continue
        uid = int(entry["uid"])
        gid = int(entry["gid"])
        share_gid = int(entry["share_gid"])
        if uid < 2001 or gid < 2001 or share_gid < 3001:
            print(f"SKIP agent {name}: uid/gid/share_gid out of safe range", file=sys.stderr)
            continue

        share_group = f"share_{name}"
        home_dir = f"/home/{name}"
        ensure_group(name, gid)
        ensure_group(share_group, share_gid)
        ensure_user(name, uid, gid, home_dir)
        run(["usermod", "-p", "*", name], check=False)

        os.makedirs(home_dir, exist_ok=True)
        os.chown(home_dir, uid, gid)
        os.chmod(home_dir, 0o700)

        workspace = os.path.join(RENDER_ROOT, name)
        for sub in ("", "skills", "skills/bin", "renders", "projects"):
            d = os.path.join(workspace, sub) if sub else workspace
            os.makedirs(d, exist_ok=True)
            os.chown(d, uid, share_gid)

        dropbox = os.path.join(SPOOL_ROOT, name)
        os.makedirs(dropbox, exist_ok=True)
        os.chown(dropbox, uid, gid)
        os.chmod(dropbox, 0o700)

        valid_agents[name] = {
            "name": name,
            "uid": uid,
            "gid": gid,
            "share_gid": share_gid,
            "share_group": share_group,
            "home_dir": home_dir,
            "workspace": workspace,
        }

    # Compute effective grants
    supp_groups = {name: [RENDER_AGENTS_GROUP] for name in valid_agents}
    target_mode = {name: "none" for name in valid_agents}

    for g in reg["grants"]:
        frm = str(g.get("from", "")).strip()
        to = str(g.get("to", "")).strip()
        mode = str(g.get("mode", "ro")).strip().lower()
        if frm not in valid_agents or to not in valid_agents or frm == to:
            continue
        if mode not in ("ro", "rw"):
            continue
        sg = valid_agents[to]["share_group"]
        if sg not in supp_groups[frm]:
            supp_groups[frm].append(sg)
        if mode == "rw":
            target_mode[to] = "rw"
        elif target_mode[to] != "rw":
            target_mode[to] = "ro"

    # Update supplementary groups, shell RC, and workspace permissions
    for name, info in valid_agents.items():
        groups_csv = ",".join(sorted(set(supp_groups[name])))
        run(["usermod", "-G", groups_csv, name])
        umask_val = "007" if target_mode[name] == "rw" else ("027" if target_mode[name] == "ro" else "077")
        write_agent_shell_rc(name, info["home_dir"], umask_val)
        apply_tree_perms(info["workspace"], info["uid"], info["share_gid"], target_mode[name])

    # Remove users in render_agents that are no longer in agents.json
    try:
        rg = grp.getgrnam(RENDER_AGENTS_GROUP)
        for member in list(rg.gr_mem):
            if member not in valid_agents:
                run(["userdel", "-r", member], check=False)
    except KeyError:
        pass

    print(f"SYNC_AGENTS_OK count={len(valid_agents)} agents={','.join(sorted(valid_agents))}")


if __name__ == "__main__":
    main()
