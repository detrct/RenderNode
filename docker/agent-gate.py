#!/usr/bin/env python3
"""Restricted SSH ForceCommand gate enforcing per-agent path isolation and failsafe alerts."""

import json
import os
import pwd
import re
import shlex
import subprocess
import sys
import uuid
from datetime import datetime, timezone

REGISTRY_PATH = "/etc/render-node/agents.json"
SPOOL_ROOT = "/var/spool/install-requests"
SFTP_SERVER = "/usr/lib/openssh/sftp-server"
GLOBAL_SKILLS = "/opt/skills"

ALLOWED_CMDS = {
    "rig-info",
    "render-status",
    "render-submit",
    "render-wait",
    "render-logs",
    "render-run",
    "render-cancel",
    "render-win",
    "request-access",
    "request-install",
    "blender",
    "ffmpeg",
    "ffprobe",
    "python3",
    "python",
    "nvidia-smi",
    "ls",
    "cat",
    "head",
    "tail",
    "mkdir",
    "rm",
    "mv",
    "cp",
    "stat",
    "du",
    "find",
    "wc",
    "pwd",
    "whoami",
    "id",
    "cd",
    "echo",
    "touch",
    "sleep",
    "true",
    "false",
    "which",
    "grep",
    "sort",
    "uniq",
    "cut",
    "tr",
    "date",
    "basename",
    "dirname",
}

VENV_BIN_DIR = "/opt/render-venv/bin"
SAFE_BIN_RE = re.compile(r"^[A-Za-z0-9._-]+$")

WRITE_CMDS = {"rm", "mv", "mkdir", "touch"}
CP_DEST_REQUIRED = {"cp"}
NAME_RE = re.compile(r"^[a-z][a-z0-9_-]{1,23}$")


def get_grants(agent):
    ro = set()
    rw = set()
    try:
        with open(REGISTRY_PATH, "r", encoding="utf-8-sig") as fh:
            data = json.load(fh)
        for g in data.get("grants") or []:
            if str(g.get("from", "")).strip() != agent:
                continue
            target = str(g.get("to", "")).strip()
            mode = str(g.get("mode", "ro")).strip().lower()
            if not NAME_RE.match(target) or target == agent:
                continue
            if mode == "rw":
                rw.add(target)
            elif mode == "ro":
                ro.add(target)
    except (OSError, ValueError, json.JSONDecodeError):
        pass
    return ro, rw


def write_security_alert(agent, raw_cmd, reason, offending_token=""):
    try:
        spool_dir = os.path.join(SPOOL_ROOT, agent)
        os.makedirs(spool_dir, exist_ok=True)
        alert_id = str(uuid.uuid4())
        payload = {
            "id": alert_id,
            "type": "security-alert",
            "agent": agent,
            "command": (raw_cmd or "")[:300],
            "reason": reason[:200],
            "offending_token": (offending_token or "")[:200],
            "timestamp": datetime.now(timezone.utc).isoformat(),
        }
        tmp = os.path.join(spool_dir, f"{alert_id}.alert.tmp")
        dst = os.path.join(spool_dir, f"{alert_id}.alert.json")
        with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
            json.dump(payload, fh, indent=2)
        os.replace(tmp, dst)
    except OSError:
        pass


def refuse_and_exit(reason):
    """Refuse a harmless mistake (unknown command, unsupported shell syntax) without a strike."""
    print(
        f"[AGENT-GATE] Not run: {reason}. No strike was recorded. "
        f"Allowed: {', '.join(sorted(ALLOWED_CMDS))}",
        file=sys.stderr,
        flush=True,
    )
    sys.exit(126)


def is_harmless(reason):
    return reason.startswith("command '") and reason.endswith("is not permitted in agent-gate")


def block_and_exit(agent, raw_cmd, reason, token=""):
    write_security_alert(agent, raw_cmd, reason, token)
    print(
        f"[SECURITY FAILSAFE] BLOCKED unauthorized access attempt by '{agent}': {reason}. "
        f"Rig owner has been notified; closing session.",
        file=sys.stderr,
        flush=True,
    )
    sys.exit(126)


def is_within(path, root):
    p = os.path.normpath(path)
    r = os.path.normpath(root)
    return p == r or p.startswith(r + os.sep)


def check_path_allowed(raw_path, cwd, own_root, ro_roots, rw_roots, allow_global_ro=True, require_write=False):
    if raw_path.startswith("~"):
        return False, "tilde expansion outside agent root is blocked"
    # Resolve relative to tracked cwd (and follow symlinks on realpath!)
    joined = raw_path if os.path.isabs(raw_path) else os.path.join(cwd, raw_path)
    resolved = os.path.realpath(joined)

    if is_within(resolved, own_root):
        return True, ""
    for r in rw_roots:
        if is_within(resolved, r):
            return True, ""
    if not require_write:
        for r in ro_roots:
            if is_within(resolved, r):
                return True, ""
        if allow_global_ro and is_within(resolved, GLOBAL_SKILLS):
            return True, ""
    return False, f"path '{raw_path}' is outside allowed folder ({own_root})"


def looks_like_path(token):
    if not token or token.startswith("http://") or token.startswith("https://"):
        return False
    # Handle flags with embedded value, e.g., --output=/foo/bar
    if token.startswith("--") and "=" in token:
        _, val = token.split("=", 1)
        return looks_like_path(val)
    if token in (".", "./"):
        return False
    if token.startswith(("/", "~", "..")):
        return True
    if "/" in token:
        return True
    return False


def extract_path_value(token):
    if token.startswith("--") and "=" in token:
        return token.split("=", 1)[1]
    return token


def split_segments(raw_cmd):
    """Split on unquoted '&&' or ';' while rejecting forbidden shell operators."""
    segments = []
    cur = []
    in_single = False
    in_double = False
    escaped = False
    i = 0
    n = len(raw_cmd)

    while i < n:
        ch = raw_cmd[i]
        if escaped:
            cur.append(ch)
            escaped = False
            i += 1
            continue
        if ch == "\\" and not in_single:
            cur.append(ch)
            escaped = True
            i += 1
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
            cur.append(ch)
            i += 1
            continue
        if ch == '"' and not in_single:
            in_double = not in_double
            cur.append(ch)
            i += 1
            continue

        if not in_single:
            if ch == "`":
                return None, "backtick command substitution is blocked"
            if ch == "$" and i + 1 < n and raw_cmd[i + 1] == "(":
                return None, "subshell substitution $(...) is blocked"
        if not in_single and not in_double:
            if ch in ("<", ">"):
                return None, f"shell redirection '{ch}' is blocked"
            if ch == "|":
                if i + 1 < n and raw_cmd[i + 1] == "|":
                    return None, "logical OR '||' operator is blocked"
                cur.append(ch)
                i += 1
                continue
            if ch == "&":
                if i + 1 < n and raw_cmd[i + 1] == "&":
                    seg = "".join(cur).strip()
                    if seg:
                        segments.append(seg)
                    cur = []
                    i += 2
                    continue
                return None, "background '&' operator is blocked"
            if ch == ";":
                seg = "".join(cur).strip()
                if seg:
                    segments.append(seg)
                cur = []
                i += 1
                continue
        cur.append(ch)
        i += 1

    if in_single or in_double:
        return None, "unclosed quote in command"
    tail = "".join(cur).strip()
    if tail:
        segments.append(tail)
    if len(segments) > 8:
        return None, "too many chained commands (max 8)"
    return segments, ""


def handle_legacy_scp(tokens, agent, raw_cmd, own_root, ro_roots, rw_roots):
    is_sink = "-t" in tokens
    is_source = "-f" in tokens
    if not (is_sink or is_source):
        block_and_exit(agent, raw_cmd, "invalid scp invocation")
    target = tokens[-1]
    ok, err = check_path_allowed(
        target,
        own_root,
        own_root,
        ro_roots,
        rw_roots,
        allow_global_ro=(not is_sink),
        require_write=is_sink,
    )
    if not ok:
        block_and_exit(agent, raw_cmd, err, target)
    os.execv("/usr/bin/scp", tokens)


def split_pipeline(segment):
    """Split a single segment on unquoted '|' into pipeline stages (max 6)."""
    stages = []
    cur = []
    in_single = False
    in_double = False
    escaped = False
    for ch in segment:
        if escaped:
            cur.append(ch)
            escaped = False
            continue
        if ch == "\\" and not in_single:
            cur.append(ch)
            escaped = True
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
            cur.append(ch)
            continue
        if ch == '"' and not in_single:
            in_double = not in_double
            cur.append(ch)
            continue
        if ch == "|" and not in_single and not in_double:
            st = "".join(cur).strip()
            if not st:
                return None, "empty pipeline stage"
            stages.append(st)
            cur = []
            continue
        cur.append(ch)
    tail = "".join(cur).strip()
    if not tail:
        return None, "empty pipeline stage"
    stages.append(tail)
    if len(stages) > 6:
        return None, "too many pipeline stages (max 6)"
    return stages, ""


def is_approved_venv_tool(exe_base):
    if not SAFE_BIN_RE.match(exe_base):
        return False
    candidate = os.path.join(VENV_BIN_DIR, exe_base)
    return os.path.isfile(candidate) and os.access(candidate, os.X_OK)


def validate_command_tokens(tokens, cwd, own_root, ro_roots, rw_roots, is_nested=False):
    if not tokens:
        return True, "", ""
    exe = tokens[0]
    exe_base = os.path.basename(exe)

    # Allow agent-owned scripts inside skills/ or projects/
    if os.path.dirname(exe) == VENV_BIN_DIR and is_approved_venv_tool(exe_base):
        allowed_exe = True
    elif "/" in exe:
        ok, err = check_path_allowed(exe, cwd, own_root, ro_roots, rw_roots, allow_global_ro=True, require_write=False)
        if not ok:
            return False, f"disallowed executable path: {err}", exe
        allowed_exe = True
    else:
        allowed_exe = (exe_base in ALLOWED_CMDS) or is_approved_venv_tool(exe_base)

    if not allowed_exe:
        return False, f"command '{exe}' is not permitted in agent-gate", exe

    # Special handling for render-run / render-submit wrappers: validate wrapped subcommand after '--'
    if exe_base in ("render-run", "render-submit") and "--" in tokens:
        sep = tokens.index("--")
        sub = tokens[sep + 1:]
        if sub:
            ok, err, bad = validate_command_tokens(sub, cwd, own_root, ro_roots, rw_roots, is_nested=True)
            if not ok:
                return False, err, bad
        args_to_check = tokens[1:sep]
    else:
        args_to_check = tokens[1:]

    req_write = exe_base in WRITE_CMDS
    # Note: for `cp src dst`, only require write on last arg; check all args safely
    for idx, tok in enumerate(args_to_check):
        if exe_base == "echo":
            continue
        if exe_base == "request-install" and tok.startswith("https://github.com/"):
            continue
        if exe_base in ("render-submit", "render-win") and tok in ("--__supervise__", "--__exec__"):
            return False, f"internal flag '{tok}' is not allowed", tok
        if looks_like_path(tok):
            pval = extract_path_value(tok)
            must_write = req_write or (exe_base in CP_DEST_REQUIRED and idx == len(args_to_check) - 1)
            ok, err = check_path_allowed(
                pval,
                cwd,
                own_root,
                ro_roots,
                rw_roots,
                allow_global_ro=(not must_write),
                require_write=must_write,
            )
            if not ok:
                return False, err, tok

    # This gate is a guardrail, not the security boundary: python3 can run any code.
    # The boundary is the container plus per-agent Linux users and file permissions.
    return True, "", ""


def main():
    agent = pwd.getpwuid(os.getuid()).pw_name
    own_root = os.path.realpath(f"/render/{agent}")
    ro_names, rw_names = get_grants(agent)
    ro_roots = [os.path.realpath(f"/render/{n}") for n in ro_names]
    rw_roots = [os.path.realpath(f"/render/{n}") for n in rw_names]

    os.environ["HOME"] = f"/home/{agent}"
    os.environ["RENDER_AGENT"] = agent
    os.environ["RENDER_HOME"] = own_root
    os.environ["PATH"] = f"{own_root}/skills/bin:{VENV_BIN_DIR}:/usr/local/bin:/usr/bin:/bin"
    prev_py = os.environ.get("PYTHONPATH", "")
    os.environ["PYTHONPATH"] = f"{own_root}/skills" + (f":{prev_py}" if prev_py else "")

    raw_cmd = os.environ.get("SSH_ORIGINAL_COMMAND", "").strip()

    # Empty SSH login: print friendly welcome & live rig info (no unrestricted interactive shell)
    if not raw_cmd:
        print(f"Connected to Render Rig as agent '{agent}' (workspace: {own_root})")
        print("Allowed commands: rig-info, render-status, render-submit, render-wait, render-logs, render-cancel, render-run, blender, ffmpeg, python3, request-access, request-install")
        print("File transfer:    scp / sftp into your private folder (/render/" + agent + ")")
        print("")
        subprocess.run(["/usr/local/bin/rig-info"], check=False)
        return 0

    # SFTP subsystem (also used by modern Windows OpenSSH scp.exe)
    if raw_cmd == "internal-sftp" or raw_cmd.startswith(SFTP_SERVER):
        os.execv(SFTP_SERVER, ["sftp-server", "-d", own_root])

    # Legacy SCP protocol (-t / -f)
    if raw_cmd == "scp" or raw_cmd.startswith("scp "):
        try:
            tokens = shlex.split(raw_cmd)
        except ValueError as exc:
            refuse_and_exit(f"malformed scp command: {exc}")
        handle_legacy_scp(tokens, agent, raw_cmd, own_root, ro_roots, rw_roots)

    segments, err = split_segments(raw_cmd)
    if err:
        refuse_and_exit(err)

    cwd = own_root
    last_rc = 0
    for seg in segments:
        stages, perr = split_pipeline(seg)
        if perr:
            refuse_and_exit(perr)

        parsed_stages = []
        for st in stages:
            try:
                tokens = shlex.split(st)
            except ValueError as exc:
                refuse_and_exit(f"malformed command syntax: {exc}")
            if tokens:
                parsed_stages.append(tokens)
        if not parsed_stages:
            continue

        # Single 'cd' command updates tracked cwd safely
        if len(parsed_stages) == 1 and os.path.basename(parsed_stages[0][0]) == "cd":
            tokens = parsed_stages[0]
            target = tokens[1] if len(tokens) > 1 else own_root
            ok, perr = check_path_allowed(target, cwd, own_root, ro_roots, rw_roots, allow_global_ro=True, require_write=False)
            if not ok:
                block_and_exit(agent, raw_cmd, perr, target)
            new_cwd = os.path.realpath(target if os.path.isabs(target) else os.path.join(cwd, target))
            if not os.path.isdir(new_cwd):
                print(f"cd: {target}: No such directory", file=sys.stderr)
                return 1
            cwd = new_cwd
            continue

        # Validate EVERY stage before starting any process in the pipeline
        for tokens in parsed_stages:
            if len(parsed_stages) > 1 and os.path.basename(tokens[0]) == "cd":
                refuse_and_exit("'cd' cannot be used inside a pipeline")
            ok, verr, bad_tok = validate_command_tokens(tokens, cwd, own_root, ro_roots, rw_roots)
            if not ok:
                if is_harmless(verr):
                    refuse_and_exit(verr)
                block_and_exit(agent, raw_cmd, verr, bad_tok)

        if len(parsed_stages) == 1:
            res = subprocess.run(parsed_stages[0], cwd=cwd, check=False)
            last_rc = res.returncode
        else:
            procs = []
            prev_stdout = None
            for idx, tokens in enumerate(parsed_stages):
                is_last = (idx == len(parsed_stages) - 1)
                proc = subprocess.Popen(
                    tokens,
                    cwd=cwd,
                    stdin=prev_stdout,
                    stdout=(None if is_last else subprocess.PIPE),
                )
                if prev_stdout is not None:
                    prev_stdout.close()
                prev_stdout = proc.stdout
                procs.append(proc)
            for p in procs:
                last_rc = p.wait()

        if last_rc != 0 and "&&" in raw_cmd:
            break

    return last_rc


if __name__ == "__main__":
    sys.exit(main())
