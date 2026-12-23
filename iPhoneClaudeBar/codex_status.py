#!/usr/bin/env python3
"""Codex CLI lifecycle hook: publish status without changing the agent's behavior."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time


def publish(payload, directory):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    sid = re.sub(r"[^A-Za-z0-9_.-]", "", str(payload.get("session_id", "")))[:128]
    if not sid or sid in (".", ".."):
        return
    target = directory / (sid + ".json")
    try:
        previous = json.loads(target.read_text())
    except (OSError, ValueError):
        previous = {}
    event = payload.get("hook_event_name")
    states = {
        "SessionStart": ("idle", "Idle"),
        "UserPromptSubmit": ("thinking", "Thinking…"),
        "PreToolUse": ("tool", "Using tool"),
        "PostToolUse": ("thinking", "Thinking…"),
        "PermissionRequest": ("permission", "Awaiting permission"),
        "Stop": ("done", "Done"),
        "Interrupt": ("idle", "Interrupted"),
        "SessionEnd": ("idle", "Idle"),
    }
    if event not in states:
        return
    state, label = states[event]
    now = time.time()
    started = previous.get("startedAt", 0)
    if event == "UserPromptSubmit" or (state in ("thinking", "tool") and not started):
        started = now
    if state not in ("thinking", "tool"):
        started = 0
    tool = payload.get("tool_name", "")
    if state == "tool":
        label = {"Bash": "Running command", "Read": "Reading", "Grep": "Searching",
                 "Glob": "Searching", "Edit": "Editing", "Write": "Writing",
                 "apply_patch": "Editing", "exec_command": "Running command"}.get(tool, label)
    out = {"state": state, "label": label, "tool": tool, "agent": "codex",
           "project": Path(payload.get("cwd") or ".").name,
           "sessionId": sid, "transcript": payload.get("transcript_path") or "",
           "startedAt": started, "ts": now}
    temporary = target.with_suffix(f".{os.getpid()}.tmp")
    temporary.write_text(json.dumps(out))
    temporary.replace(target)
    if event == "SessionStart":
        app = Path("/Applications/claudestatus.app")
        if app.exists():
            subprocess.Popen(["/usr/bin/open", "-g", str(app)],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    try:
        publish(json.load(sys.stdin), Path.home() / ".claude/statusbar/codex-sessions.d")
    except (OSError, ValueError, TypeError):
        pass  # A status indicator must never interrupt a coding session.
    print("{}")
