"""Codex session status (desktop app, CLI and `codex exec`) from local rollout logs.

A turn is running from its task_started event until task_complete or turn_aborted, no matter how
long a command stays silent in between, as long as a Codex process still holds the log open. Hooks
(codex_status.py) add the one thing the log lacks: that a permission dialog is showing.

Only event metadata is read; no messages, prompts or tool arguments are published.
"""
from datetime import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import time

ROLLOUTS = Path.home() / ".codex/sessions"
HOOKS = Path.home() / ".claude/statusbar/codex-sessions.d"
RECENT_SECS = 24 * 3600
CHUNK = 1 << 20
MAX_LOOKBACK = 64 * CHUNK

STARTED = ("task_started", "turn_started")
FINISHED = ("task_complete", "turn_complete")
ABORTED = ("turn_aborted", "task_aborted")
_TURN_EVENT = re.compile(
    rb'"type":\s*"(?:%s)"' % "|".join(STARTED + FINISHED + ABORTED).encode())
_LABELS = {"exec": "Running command", "exec_command": "Running command", "shell": "Running command",
           "shell_command": "Running command", "write_stdin": "Running command",
           "apply_patch": "Editing", "update_plan": "Planning", "spawn_agent": "Delegating",
           "wait_agent": "Delegating", "view_image": "Reading"}


class Rollout:
    """Follows one log, reading only what was appended since the last look."""

    def __init__(self, path):
        self.path = path
        with path.open("rb") as stream:
            self.meta = json.loads(stream.readline()).get("payload", {})
            self.offset = self._last_turn_event(stream)
        self.open = False
        self.started = 0
        self.state, self.label, self.tool, self.ts = "idle", "Idle", "", 0

    @staticmethod
    def _last_turn_event(stream):
        """Start of the line holding the newest turn event; long turns push it far from the end."""
        size = stream.seek(0, os.SEEK_END)
        end = size
        while end > 0 and size - end < MAX_LOOKBACK:
            start = max(0, end - CHUNK)
            stream.seek(start)
            data = stream.read(end - start + 64)  # overlap, so a split match is still seen
            hits = list(_TURN_EVENT.finditer(data))
            if hits:
                position = start + hits[-1].start()
                back = max(0, position - 4096)
                stream.seek(back)
                newline = stream.read(position - back).rfind(b"\n")
                return back + newline + 1
            end = start
        return end

    def update(self):
        with self.path.open("rb") as stream:
            stream.seek(self.offset)
            data = stream.read()
        complete = data.rfind(b"\n") + 1  # leave a half-written line for next time
        self.offset += complete
        for line in data[:complete].splitlines():
            try:
                self.feed(json.loads(line))
            except (ValueError, KeyError, TypeError, AttributeError):
                continue

    def feed(self, record):
        payload = record.get("payload") or {}
        kind = payload.get("type")
        stamp = datetime.fromisoformat(record["timestamp"].replace("Z", "+00:00")).timestamp()
        state = label = None
        tool = ""
        if record.get("type") == "event_msg":
            if kind in STARTED:
                self.open, self.started = True, stamp
                state, label = "thinking", "Thinking…"
            elif kind in FINISHED:
                self.open, self.started = False, 0
                state, label = "done", "Done"
            elif kind in ABORTED:
                self.open, self.started = False, 0
                state, label = "idle", "Interrupted"
        elif record.get("type") == "response_item" and self.open:
            if kind in ("function_call", "custom_tool_call"):
                tool = payload.get("name", "")
                state, label = "tool", _LABELS.get(tool, "Using tool")
                if tool.endswith("request_user_input"):
                    state, label = "waiting", "Waiting for you"
            elif kind in ("function_call_output", "custom_tool_call_output", "reasoning", "message"):
                state, label = "thinking", "Thinking…"
        if state:
            self.state, self.label, self.tool, self.ts = state, label, tool, stamp
        elif self.open:
            self.ts = max(self.ts, stamp)

    def item(self):
        source = self.meta.get("source")
        return {"agent": "codex",
                "client": "desktop" if "desktop" in str(self.meta.get("originator")).lower() else "cli",
                "state": self.state, "label": self.label, "tool": self.tool,
                "project": Path(self.meta.get("cwd") or ".").name,
                "sessionId": self.meta.get("id") or self.meta.get("session_id") or "",
                "subagent": isinstance(source, dict),
                "transcript": str(self.path), "startedAt": self.started, "ts": self.ts}


_rollouts = {}
_scan = {"at": -1e9, "items": []}
_held = {"at": -1e9, "paths": None}


def held_open():
    """Logs a live Codex process is writing, or None when that cannot be determined."""
    if time.monotonic() - _held["at"] >= 5:
        try:
            out = subprocess.run(["/usr/sbin/lsof", "-nP", "-w", "-a", "-c", "codex", "-Fn"],
                                 capture_output=True, text=True, timeout=5).stdout
            paths = {line[1:] for line in out.splitlines() if line.endswith(".jsonl")}
        except (OSError, subprocess.TimeoutExpired):
            paths = None
        _held.update(at=time.monotonic(), paths=paths)
    return _held["paths"]


def _permission_pending(item):
    try:
        hook = json.loads((HOOKS / f"{item['sessionId']}.json").read_text())
    except (OSError, ValueError):
        return False
    return hook.get("state") == "permission" and float(hook.get("ts") or 0) >= item["ts"]


def read_codex_activity():
    if time.monotonic() - _scan["at"] < 1:
        return _scan["items"]
    now, items, seen = time.time(), [], set()
    for path in ROLLOUTS.rglob("*.jsonl"):
        try:
            if now - path.stat().st_mtime > RECENT_SECS:
                continue
            seen.add(path)
            rollout = _rollouts.get(path)
            if rollout is None or path.stat().st_size < rollout.offset:
                rollout = _rollouts[path] = Rollout(path)
            rollout.update()
        except (OSError, ValueError, AttributeError):
            continue
        item = rollout.item()
        if rollout.open:
            held = held_open()
            if held is not None and now - rollout.started > 10 and str(path) not in held:
                item.update(state="idle", label="Stopped", startedAt=0)  # Codex quit mid-turn
            elif _permission_pending(item):
                item.update(state="permission", label="Awaiting permission")
        if item["subagent"]:
            if item["state"] not in ("thinking", "tool"):
                continue  # only a subagent still at work matters; its parent reports the result
            item.update(state="tool", label="Subagent working")
        items.append(item)
    for path in set(_rollouts) - seen:
        del _rollouts[path]
    _scan.update(at=time.monotonic(), items=items)
    return items
