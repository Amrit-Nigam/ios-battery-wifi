"""python3 -m unittest test_agent_activity   (no network, no real sessions touched)"""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import agent_activity as agents
import codex_activity as codex

NOW = 1_800_000_000.0


def record(status, since=NOW, **extra):
    return {"pid": 1, "sessionId": "s", "cwd": "/x/app", "status": status, "entrypoint": "claude-desktop",
            "statusUpdatedAt": since * 1000, "promptedAt": (NOW - 600) * 1000, **extra}


def hook(state, ts=NOW, **extra):
    return {"state": state, "ts": ts, "label": "Running command", "tool": "Bash", **extra}


def claude(status, last_hook=None, job=False, **extra):
    return agents.claude_session(record(status, **extra), last_hook or {}, job)


class ClaudeStates(unittest.TestCase):
    def test_long_silent_command_is_still_working(self):
        item = claude("busy", hook("tool", NOW - 1500), since=NOW - 1600)
        self.assertEqual((item["state"], item["label"]), ("tool", "Running command"))
        self.assertTrue(agents.holds_mac(item, NOW))

    def test_permission_then_approved(self):
        self.assertEqual(claude("waiting", hook("permission"), waitingFor="permission prompt")["state"], "permission")
        self.assertEqual(claude("busy", hook("permission"))["state"], "tool")

    def test_question_dialog(self):
        self.assertEqual(claude("waiting", hook("tool"), waitingFor="dialog open")["state"], "waiting")

    def test_finished_turn_is_done(self):
        self.assertEqual(claude("idle", hook("done"))["state"], "done")

    def test_interrupted_turn_is_idle_not_done(self):
        self.assertEqual(claude("idle", hook("tool"))["state"], "idle")
        self.assertEqual(claude("idle", hook("done", NOW - 900))["state"], "idle")  # the turn before

    def test_background_job_keeps_working_but_dev_server_does_not(self):
        self.assertEqual(claude("shell", hook("done"), job=True)["state"], "tool")
        self.assertEqual(claude("shell", hook("done"), job=False)["state"], "done")

    def test_shell_serving_a_port_is_not_a_job(self):
        table = {1: (0, "claude"), 2: (1, "/bin/zsh"), 3: (2, "node"), 4: (1, "node")}
        self.assertTrue(agents._has_background_job(1, table, set()))
        self.assertFalse(agents._has_background_job(1, table, {3}))
        self.assertFalse(agents._has_background_job(1, {1: (0, "claude"), 4: (1, "node")}, set()))


class Summary(unittest.TestCase):
    def item(self, state, age=0, **extra):
        return {"state": state, "label": state, "ts": NOW - age, "startedAt": 0, "transcript": "", **extra}

    def test_one_finishing_does_not_hide_the_one_still_working(self):
        result = agents.summarize([self.item("done", 1), self.item("tool", 40)], NOW)
        self.assertEqual((result["primary"]["state"], result["working"], result["hold"]), ("tool", 1, True))

    def test_green_light_then_release(self):
        self.assertTrue(agents.summarize([self.item("done", 80)], NOW)["hold"])
        after = agents.summarize([self.item("done", 100)], NOW)
        self.assertEqual((after["primary"]["state"], after["hold"]), ("idle", False))

    def test_unanswered_question_releases_eventually(self):
        self.assertTrue(agents.summarize([self.item("permission", 1700)], NOW)["hold"])
        self.assertFalse(agents.summarize([self.item("permission", 1900)], NOW)["hold"])

    def test_hung_work_releases_eventually(self):
        self.assertTrue(agents.summarize([self.item("tool", 7000)], NOW)["hold"])
        self.assertFalse(agents.summarize([self.item("tool", 7300)], NOW)["hold"])

    def test_nothing_running(self):
        self.assertEqual(agents.summarize([], NOW)["primary"]["state"], "idle")
        self.assertFalse(agents.summarize([self.item("idle")], NOW)["hold"])


class CodexLog(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "rollout.jsonl"
        self.add("session_meta", None, id="c", cwd="/x/app", originator="Codex Desktop", source="vscode")

    def add(self, record_type, kind, **payload):
        with self.path.open("a") as stream:
            stream.write(json.dumps({"timestamp": "2027-01-15T08:00:00.000Z", "type": record_type,
                                     "payload": {"type": kind, **payload}}, separators=(",", ":")) + "\n")

    def state(self, rollout):
        rollout.update()
        return rollout.item()["state"]

    def test_turn_from_start_to_finish(self):
        self.add("event_msg", "task_started")
        rollout = codex.Rollout(self.path)
        self.assertEqual(self.state(rollout), "thinking")
        self.add("response_item", "custom_tool_call", name="exec")
        self.assertEqual(self.state(rollout), "tool")
        self.assertEqual(rollout.item()["label"], "Running command")
        self.add("response_item", "message", role="assistant", phase="final_answer")
        self.assertEqual(self.state(rollout), "thinking")  # not over until the turn says so
        self.add("event_msg", "task_complete")
        self.add("event_msg", "item_completed")
        self.assertEqual(self.state(rollout), "done")
        self.assertEqual(rollout.item()["client"], "desktop")

    def test_interrupted(self):
        self.add("event_msg", "task_started")
        self.add("event_msg", "turn_aborted")
        self.assertEqual(self.state(codex.Rollout(self.path)), "idle")

    def test_turn_start_far_from_the_end_is_found(self):
        self.add("event_msg", "task_complete")
        self.add("event_msg", "task_started")
        for _ in range(40):
            self.add("response_item", "reasoning", text='x' * 100_000 + '"type":"task_complete"')
        self.assertEqual(self.state(codex.Rollout(self.path)), "thinking")

    def test_half_written_line_is_read_once_complete(self):
        rollout = codex.Rollout(self.path)
        line = '{"timestamp":"2027-01-15T08:00:00.000Z","type":"event_msg","payload":{"type":"task_started"}}\n'
        with self.path.open("a") as stream:
            stream.write(line[:50])
        self.assertEqual(self.state(rollout), "idle")
        with self.path.open("a") as stream:
            stream.write(line[50:])
        self.assertEqual(self.state(rollout), "thinking")

    def test_codex_quitting_mid_turn_is_not_working(self):
        self.add("event_msg", "task_started")
        os.utime(self.path, (NOW, NOW))
        for held, expected in (({str(self.path)}, "thinking"), (set(), "idle"), (None, "thinking")):
            codex._scan["at"] = -1e9
            codex._rollouts.clear()
            with mock.patch.object(codex, "ROLLOUTS", self.path.parent), \
                    mock.patch.object(codex, "held_open", lambda: held), \
                    mock.patch.object(codex.time, "time", lambda: NOW + 60):
                self.assertEqual([i["state"] for i in codex.read_codex_activity()], [expected])


if __name__ == "__main__":
    unittest.main()
