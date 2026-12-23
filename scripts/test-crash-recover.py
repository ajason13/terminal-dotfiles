#!/usr/bin/env python3
"""Fixture tests for bin/crash-recover: a fake crash at a fixed time, with no real session or tmux involved."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

BIN = Path(__file__).resolve().parent.parent / "bin/crash-recover"
CRASH = datetime(2026, 12, 22, 17, 24).timestamp()
A, B, C = ("%s-0000-0000-0000-000000000000" % (x * 8) for x in "abc")


def iso(minutes_before):
    return datetime.fromtimestamp(CRASH - minutes_before * 60, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def said(role, text, ago):
    return {"type": role, "timestamp": iso(ago), "cwd": "/repo", "entrypoint": "cli",
            "message": {"content": [{"type": "text", "text": text}]}}


def tool(tool_id, ago, description="Run checks", result=None):
    rows = [{"type": "assistant", "timestamp": iso(ago), "message": {"content": [
        {"type": "tool_use", "id": tool_id, "name": "Bash", "input": {"description": description}}]}}]
    if result is not None:
        rows.append({"type": "user", "timestamp": iso(ago), "message": {"content": [
            {"type": "tool_result", "tool_use_id": tool_id, "content": result}]}})
    return rows


class CrashRecover(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for name in ("sessions", "projects/repo", "saves", "state"):
            (self.root / name).mkdir(parents=True)

    def talk(self, sid, rows, touched_ago=None):
        file = self.root / f"projects/repo/{sid}.jsonl"
        file.write_text("".join(json.dumps(r) + "\n" for r in rows))
        last = max(r["timestamp"] for r in rows if "timestamp" in r)
        at = datetime.fromisoformat(last.replace("Z", "+00:00")).timestamp()
        at = at if touched_ago is None else CRASH - touched_ago * 60
        os.utime(file, (at, at))

    def running(self, sid, pane="%1"):
        (self.root / f"sessions/{sid}.json").write_text(json.dumps(
            {"pid": os.getpid(), "sessionId": sid, "tmux": f"work:@1.{pane}", "kind": "interactive"}))

    def save(self, *rows, ago=5):
        file = self.root / "saves/tmux_resurrect_x.txt"
        file.write_text("".join("\t".join(r) + "\n" for r in rows))
        os.utime(file, (CRASH - ago * 60,) * 2)

    def run_tool(self):
        env = dict(os.environ, CLAUDE_SESSIONS_DIR=str(self.root / "sessions"), ORG_LOCK_STATE_DIR=str(self.root / "state"),
                   CLAUDE_PROJECTS_DIR=str(self.root / "projects"), RESURRECT_DIR=str(self.root / "saves"))
        done = subprocess.run([sys.executable, str(BIN), "--since", "2026-12-22T17:24"], env=env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        parts = done.stdout.split("\n## ")
        return {p.split(" (")[0]: p for p in parts[1:]}

    def test_session_started_after_the_save_is_reported_with_its_pane(self):
        self.save(["pane", "work", "2", "0", ":", "1", ":/repo", "1", "zsh", "54342", ":"])  # untitled, unrepaired row
        self.talk(A, [said("user", "go", 3), said("assistant", "done", 2)])
        out = self.run_tool()["Not running"]
        self.assertIn(f"cd '/repo' && claude --resume {A}", out)
        self.assertIn("pane work:2.1", out)

    def test_saved_session_that_did_not_come_back_is_reported_even_when_long_idle(self):
        self.save(["pane", "work", "1", "0", ":", "1", "t", ":/repo", "1", "claude", f":claude --resume {A}"])
        self.talk(A, [said("user", "go", 600), said("assistant", "done", 599)])
        self.assertIn(A, self.run_tool()["Not running"])

    def test_running_or_already_resumed_sessions_are_not_missing(self):
        self.save(["window"])
        self.running(A)
        self.talk(A, [said("user", "go", 3), said("assistant", "done", 2)])
        self.talk(B, [said("user", "go", 3), said("assistant", "done", 2)], touched_ago=-10)
        self.assertTrue(self.run_tool()["Not running"].startswith("Not running (0)"))

    def test_pane_on_the_conversation_before_a_rotation_points_to_the_new_one(self):
        self.save(["window"])
        self.running(A, "%7")
        title = {"type": "custom-title", "customTitle": "Orchestrator"}
        self.talk(A, [title, said("user", "go", 60), said("assistant", "rotation ready", 4)])
        self.talk(B, [title, said("user", "read the resume prompt", 3), said("assistant", "ok", 2)])
        out = self.run_tool()
        self.assertIn(f"/resume {B}", out["On an outdated conversation"])
        self.assertIn("%7", out["On an outdated conversation"])
        self.assertTrue(out["Not running"].startswith("Not running (0)"))

    def test_only_the_end_of_a_handoff_chain_is_missing(self):
        self.save(["window"], ago=30)
        self.talk(A, [said("user", "go", 20), said("assistant", "handed off", 10)])
        self.talk(B, [said("user", f"Read handoffs/{A}.md and continue", 9), said("assistant", "ok", 8)])
        out = self.run_tool()["Not running"]
        self.assertIn(B, out)
        self.assertNotIn(A, out)

    def test_cut_off_calls_and_background_jobs_are_listed_but_finished_ones_are_not(self):
        self.save(["window"])
        self.running(A)
        self.running(C, "%3")
        started = "Command running in background with ID: %s. Output"
        self.talk(A, [said("user", "go", 9)] + tool("t1", 8, "Long suite", started % "bg1")
                  + tool("t2", 7, "Quick lint", started % "bg2")
                  + [said("user", "<task-id>bg2</task-id> completed", 6)] + tool("t3", 5, "Claim the org"))
        self.talk(C, [said("user", "go", 9)] + tool("t4", 8, "Read", "text") + [said("assistant", "all done", 7)])
        out = self.run_tool()["Cut off mid-work"]
        self.assertIn("background, may have died: Bash: Long suite", out)
        self.assertIn("no result: Bash: Claim the org", out)
        self.assertNotIn("Quick lint", out)
        self.assertNotIn("%3", out)

    def test_open_org_lines(self):
        self.save(["window"])
        (self.root / "state/announce.log").write_text("\n".join([
            "2026-12-22T16:00:00 CLAIM canarys s1 pane=%1 P2", "2026-12-22T16:30:00 RELEASE canarys s1 pane=%1 done",
            "2026-12-22T17:00:00 CLAIM canarys s2 pane=%2 P2", "2026-12-22T17:10:00 WAIT canarys s3 pane=%3 P2",
            "2026-12-22T18:00:00 WAIT canarys s4 pane=%4 P2", "2026-12-22T17:00:00 INTENT - s5 pane=%5 pid=1 BB-1 x"]) + "\n")
        out = self.run_tool()["Org claims and waits open at the crash"]
        self.assertIn("(2)", out)
        self.assertIn("s2", out)
        self.assertIn("s3", out)


if __name__ == "__main__":
    unittest.main()
