"""One status per running Claude Code and Codex session, from what each tool records itself.

Claude Code (desktop and CLI) keeps ~/.claude/sessions/<pid>.json with a live `status`:
  busy    -> a turn or a background agent is running, however long it stays silent
  waiting -> a dialog needs the user
  shell   -> the turn ended but a background command is still running
  idle    -> nothing is running (also right after Esc, where no Stop hook fires)
The hooks only add detail to that: which tool, and whether an idle session finished or was stopped.

Codex (desktop, CLI, exec) appends turn start/end events to its rollout log; see codex_activity.
"""
import json
import os
from pathlib import Path
import subprocess
import threading
import time

from codex_activity import read_codex_activity

HOME = Path.home()
CLAUDE_SESSIONS = HOME / ".claude/sessions"
CLAUDE_HOOKS = HOME / ".claude/statusbar/claude-sessions.d"
# Sessions that plugins run for themselves; they are not the user's work.
IGNORED_CWDS = (str(HOME / ".claude-mem"),)

WORKING = ("thinking", "tool")
NEEDS_YOU = ("waiting", "permission")

DONE_HOLD_SECS = 90          # green light, then back to the eyes
NEEDS_YOU_FIRST_SECS = 600   # a fresh question outranks other sessions' work; an old one doesn't
NEEDS_YOU_HOLD_SECS = 1800   # stay awake this long for an answer, then let the Mac sleep
STALL_SECS = 2 * 3600        # "working" with no sign of life for this long no longer holds the Mac

_lock = threading.Lock()
_cached = {"at": -1e9, "value": None}
_memo = {}


def _every(seconds, key, fn):
    """Reuse fn()'s result for a few seconds; the status is polled several times a second."""
    at, value = _memo.get(key, (-1e9, None))
    if time.monotonic() - at >= seconds:
        value = fn()
        _memo[key] = (time.monotonic(), value)
    return value


def _run(*argv):
    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def _processes():
    """{pid: (parent pid, executable path)}"""
    table = {}
    for line in _run("/bin/ps", "-axo", "pid=,ppid=,comm=").splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3:
            table[int(parts[0])] = (int(parts[1]), parts[2])
    return table


def _listening_pids():
    out = _run("/usr/sbin/lsof", "-nP", "-w", "-iTCP", "-sTCP:LISTEN", "-Fp")
    return {int(line[1:]) for line in out.splitlines() if line[:1] == "p"}


def _has_background_job(pid, processes, listening):
    """True if one of the session's shells is doing work, as opposed to serving a port.

    A dev server left running never finishes, so it must not keep the Mac awake all night.
    """
    children = {}
    for child, (parent, _) in processes.items():
        children.setdefault(parent, []).append(child)
    for child in children.get(pid, []):
        if os.path.basename(processes[child][1]).lstrip("-") not in ("zsh", "bash", "sh"):
            continue
        tree, queue = set(), [child]
        while queue:
            current = queue.pop()
            if current not in tree:
                tree.add(current)
                queue.extend(children.get(current, []))
        if not tree & listening:
            return True
    return False


def _load(path):
    try:
        data = json.loads(Path(path).read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _mtime(path):
    try:
        return os.path.getmtime(path) if path else 0.0
    except OSError:
        return 0.0


def claude_session(record, hook, background_job):
    """Merge Claude's own session record with the last hook event. Pure, so it can be tested."""
    status = record.get("status")
    since = float(record.get("statusUpdatedAt") or 0) / 1000
    prompted = float(record.get("promptedAt") or 0) / 1000
    hook_state, hook_ts = hook.get("state"), float(hook.get("ts") or 0)
    item = {
        "agent": "claude",
        "client": "desktop" if record.get("entrypoint") == "claude-desktop" else "cli",
        "state": "idle", "label": "Idle", "tool": "",
        "project": os.path.basename(record.get("cwd") or ""),
        "sessionId": record.get("sessionId") or "",
        "transcript": hook.get("transcript") or "",
        "startedAt": 0, "ts": max(since, hook_ts),
    }

    if status == "busy":
        item.update(state="thinking", label="Thinking…")
        if hook_state == "tool":
            item.update(state="tool", label=hook.get("label") or "Working", tool=hook.get("tool") or "")
        elif hook_state == "permission":  # just approved; no hook fires until the tool finishes
            item.update(state="tool", label="Using tool", tool=hook.get("tool") or "")
    elif status == "waiting":
        if "permission" in (record.get("waitingFor") or "permission"):
            item.update(state="permission", label="Awaiting permission")
        else:
            item.update(state="waiting", label="Waiting for you")
        item["ts"] = since
    elif status == "shell" and background_job:
        item.update(state="tool", label="Background task running")
    elif status in ("idle", "shell"):
        if hook_state == "done" and hook_ts >= prompted - 2:
            item.update(state="done", label="Done", ts=hook_ts)
    if item["state"] in WORKING:
        item["startedAt"] = prompted or since
    return item


def _claude_sessions(now):
    items, live = [], set()
    processes = _every(3, "ps", _processes)
    for path in CLAUDE_SESSIONS.glob("*.json"):
        record = _load(path)
        pid = record.get("pid")
        if "claude" not in processes.get(pid, (0, ""))[1].lower():
            continue  # crashed or killed; its record was left behind
        live.add(record.get("sessionId"))
        if (record.get("cwd") or "").startswith(IGNORED_CWDS):
            continue
        job = record.get("status") == "shell" and _has_background_job(
            pid, processes, _every(10, "listen", _listening_pids))
        hook = _load(CLAUDE_HOOKS / f"{record.get('sessionId')}.json")
        items.append(claude_session(record, hook, job))
    # `claude -p` exits the moment it finishes, so its green light comes from the hook alone.
    for path in CLAUDE_HOOKS.glob("*.json"):
        if path.stem in live or now - _mtime(path) > DONE_HOLD_SECS:
            continue
        hook = _load(path)
        if hook.get("state") == "done":
            items.append({**hook, "agent": "claude", "client": "cli", "startedAt": 0})
    return items


def holds_mac(item, now):
    """Should this session keep the Mac awake?"""
    quiet = now - max(float(item.get("ts") or 0), _mtime(item.get("transcript")))
    if item["state"] in WORKING:
        return quiet <= STALL_SECS
    if item["state"] in NEEDS_YOU:
        return quiet <= NEEDS_YOU_HOLD_SECS
    return item["state"] == "done"


def _rank(item, now):
    fresh_question = item["state"] in NEEDS_YOU and now - item["ts"] <= NEEDS_YOU_FIRST_SECS
    order = 4 if fresh_question else {"thinking": 3, "tool": 3, "done": 2, "waiting": 1,
                                      "permission": 1}.get(item["state"], 0)
    return order, item["ts"]


def summarize(items, now):
    """Pick the session to show and decide whether any of them needs the Mac awake."""
    for item in items:
        if item["state"] == "done" and now - item["ts"] > DONE_HOLD_SECS:
            item.update(state="idle", label="Idle")
    items = sorted(items, key=lambda item: _rank(item, now), reverse=True)
    primary = items[0] if items else {
        "agent": "claude", "state": "idle", "label": "Idle", "tool": "", "project": "",
        "sessionId": "", "transcript": "", "startedAt": 0, "ts": 0}
    return {"primary": primary, "sessions": items,
            "working": sum(item["state"] in WORKING for item in items),
            "hold": any(holds_mac(item, now) for item in items)}


def read_agents():
    with _lock:
        if time.monotonic() - _cached["at"] >= 0.5:
            now = time.time()
            items = _claude_sessions(now) + [dict(item) for item in read_codex_activity()]
            _cached.update(at=time.monotonic(), value=summarize(items, now))
        return _cached["value"]
