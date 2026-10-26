"""Split-specific observable checks. Uses only work fixtures and explicit metadata."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import urllib.parse
import urllib.request

from test_regression import ROOT, SCRIPT, studio, installer

WORK = ROOT.parents[1] / "work" / "personal-board-split"
DESIGN = ROOT.parent / "design-studio"
LEGACY = DESIGN / "plugin" / "skills" / "design-studio" / "scripts" / "design_studio.py"
COLLECTOR = SCRIPT.with_name("collect_activity.py")
OLD_COLLECTOR = Path.home() / ".codex" / "plugins" / "cache" / "design-studio-personal" / "design-studio" / "1.1.0" / "skills" / "design-studio" / "scripts" / "collect_activity.py"


class SplitTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="split-", dir=WORK)
        self.base = Path(self.temp.name)
        self.data = self.base / "data"
        self.store = None
        self.env = dict(os.environ)
        self.env["PERSONAL_BOARD_DATA_DIR"] = str(self.data)
        self.env["DESIGN_STUDIO_DATA_DIR"] = str(self.data)

    def tearDown(self):
        if self.store:
            self.store.db.close()
        self.temp.cleanup()

    def open_store(self):
        if not self.store:
            self.store = studio.Store(self.data)
        return self.store

    def payload(self, cwd, event="PostToolUse", **changes):
        value = {"hook_event_name": event, "cwd": str(cwd), "session_id": "session-1", "turn_id": "turn-1", "tool_name": "functions.exec", "tool_use_id": "tool-1", "model": "provided-model"}
        return {**value, **changes}

    def replay(self, value, script=COLLECTOR, command=None, env=None):
        raw = value if isinstance(value, bytes) else json.dumps(value).encode()
        result = subprocess.run(command or [sys.executable, "-B", str(script)], input=raw, env=env or self.env, capture_output=True, timeout=8)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))

    def cli(self, *args, script=LEGACY):
        result = subprocess.run([sys.executable, "-B", str(script), "--data-dir", str(self.data), *args], env=self.env, capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def test_unregistered_design_development_research_and_same_names_auto_appear(self):
        directories = [self.base / "design" / "demo", self.base / "development" / "demo", self.base / "research" / "sources"]
        for cwd in directories:
            cwd.mkdir(parents=True)
            self.replay(self.payload(cwd))
        store = self.open_store()
        self.assertEqual(store.listing(), [])
        projects = store.projects()
        self.assertEqual(len(projects), 3)
        self.assertEqual(len([item for item in projects if item["name"] == "demo"]), 2)
        self.assertEqual(len({item["id"] for item in projects}), 3)
        self.assertTrue(all(item["task_count"] == 0 for item in projects))
        service = studio.start_service(self.data, 0)
        try:
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            for cwd in directories:
                scope = studio.scope_key(str(cwd))
                with opener.open(service["url"] + "/api/activity?scope=" + urllib.parse.quote(scope)) as response:
                    rows = json.load(response)["activity"]
                self.assertEqual(len(rows), 1)
                self.assertEqual(rows[0]["scope_root"], scope)
            with opener.open(service["url"] + "/api/projects") as response:
                self.assertEqual(len(json.load(response)["projects"]), 3)
        finally:
            studio.stop_service(self.data)

    def test_old_and_new_provider_dedup_privacy_and_task_conclusions(self):
        if not OLD_COLLECTOR.is_file():
            self.skipTest("read-only existing legacy cache not available")
        root = self.base / "registered"
        (root / "child").mkdir(parents=True)
        store = self.open_store()
        task = store.create("旧设计任务", "保留明确目标", project_path=str(root))
        store.create("同根第二别名", "另一个目标", project_path=str(root))
        before = store.task(task["id"])
        secret = "SECRET_RAW_CODE_COMMAND_NEVER_SAVE"
        for event in ("PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop", "Stop", "Interrupt"):
            value = self.payload(root / "child", event, agent_id="agent-1", agent_type="design_engineer", tool_input={"command": secret}, tool_response={"exit_code": 0, "stdout": secret}, messages=[secret])
            self.replay(value, OLD_COLLECTOR)
            self.replay(value)
        rows = store.activities()
        self.assertEqual(len(rows), 6)
        self.assertTrue(all(row["scope_root"] == studio.scope_key(str(root)) for row in rows))
        self.assertEqual(store.task(task["id"]), before)
        self.assertNotIn(secret, json.dumps(rows))
        for file in self.data.glob("studio.sqlite3*"):
            self.assertNotIn(secret.encode(), file.read_bytes())

    def test_legacy_cli_start_status_list_verify_and_review_with_source_check(self):
        root = self.base / "research"
        root.mkdir()
        created = self.cli("create", "--project", "资料核验", "--project-path", str(root), "--title", "核对原始资料")
        self.assertEqual(self.cli("list")[0]["id"], created["id"])
        source = self.base / "primary-source.txt"
        source.write_text("原始资料数值 = 42", encoding="utf-8")
        actual = source.read_text(encoding="utf-8")
        self.assertIn("42", actual)
        proof = self.cli("evidence", created["id"], "--actor", "engineering", "--kind", "test", "--title", "一手来源检查", "--text", "已逐字核对本地原始资料：" + actual)
        verified = self.cli("verify", created["id"], "--result", "pass", "--evidence", proof["id"], "--summary", "资料核对通过；未声称执行代码测试")
        self.assertEqual(verified["status"], "awaiting_review")
        reviewed = self.cli("review", created["id"], "approve", "--actor", "main", "--note", "复核原始资料和检查范围")
        self.assertEqual(reviewed["status"], "accepted")
        first = self.cli("start", "--port", "0")
        try:
            self.assertEqual(first["service"], "personal-board")
            self.assertEqual(self.cli("status")["instance"], first["instance"])
            self.assertEqual(self.cli("start", "--port", "0")["instance"], first["instance"])
        finally:
            self.cli("stop")

    def test_existing_snapshot_ids_evidence_and_activity_are_preserved(self):
        snapshot = WORK / "pre-split.sqlite3"
        self.assertTrue(snapshot.is_file())
        self.data.mkdir()
        shutil.copy2(snapshot, self.data / "studio.sqlite3")
        db = sqlite3.connect(self.data / "studio.sqlite3")
        before = {name: db.execute("SELECT id FROM " + name + " ORDER BY id").fetchall() for name in ("tasks", "evidence", "events", "activity")}
        proof = db.execute("SELECT id,file_name FROM evidence WHERE file_name<>'' LIMIT 1").fetchone()
        db.close()
        store = self.open_store()
        after = {name: [tuple(row) for row in store.db.execute("SELECT id FROM " + name + " ORDER BY id")] for name in before}
        self.assertEqual(before, after)
        self.assertEqual(len(store.listing()), len(before["tasks"]))
        self.assertTrue(store.activities())
        if proof:
            original = Path.home() / "Documents" / "Codex" / "design-studio-data" / "evidence" / proof[1]
            self.assertEqual(original.resolve().parent, original.parent.resolve())
            copied = self.data / "evidence" / proof[1]
            shutil.copy2(original, copied)
            self.assertEqual(hashlib.sha256(original.read_bytes()).digest(), hashlib.sha256(copied.read_bytes()).digest())
            evidence = next(item for item in store.detail(store.db.execute("SELECT task_id FROM evidence WHERE id=?", (proof[0],)).fetchone()[0])["evidence"] if item["id"] == proof[0])
            self.assertEqual(evidence["file_url"], "/evidence/" + proof[0])

    def test_eight_parallel_events_out_of_order_bad_inputs_and_lock_fail_open(self):
        root = self.base / "activity-only"
        root.mkdir()
        store = self.open_store()
        processes = []
        for i in range(8):
            value = self.payload(root, "Stop" if i == 0 else "PostToolUse", tool_use_id="tool-" + str(i), turn_id="turn-" + str(i))
            process = subprocess.Popen([sys.executable, "-B", str(COLLECTOR)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.env)
            process.stdin.write(json.dumps(value).encode())
            process.stdin.close()
            process.stdin = None
            processes.append(process)
        for process in processes:
            output, error = process.communicate(timeout=8)
            self.assertEqual((process.returncode, output, error), (0, b"", b""))
        self.assertEqual(len(store.activities()), 8)
        self.assertEqual(store.listing(), [])
        self.replay(b"not-json")
        self.replay({**self.payload(root), "cwd": "relative"})
        store.db.execute("BEGIN IMMEDIATE")
        try:
            self.replay(self.payload(root, tool_use_id="locked-event"))
        finally:
            store.db.rollback()
        self.assertEqual(len(store.activities()), 8)

    def test_bootstrap_with_spaces_runs_under_windows_shells(self):
        if os.name != "nt":
            self.skipTest("Windows command contract")
        root = self.base / "project"
        root.mkdir()
        plugin = self.base / "plugin path with spaces"
        shutil.copytree(ROOT / "plugin", plugin, ignore=shutil.ignore_patterns("__pycache__"))
        env = dict(self.env)
        env["PLUGIN_ROOT"] = str(plugin)
        hooks = json.loads((plugin / "hooks" / "hooks.json").read_text(encoding="utf-8"))
        command = hooks["hooks"]["PostToolUse"][0]["hooks"][0]["commandWindows"]
        self.replay(self.payload(root), command="cmd.exe /d /s /c " + command, env=env)
        self.replay(self.payload(root, tool_use_id="ps-tool"), command=[shutil.which("pwsh") or "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command], env=env)
        self.assertEqual(len(self.open_store().activities()), 2)

    def test_split_installer_preserves_models_agents_and_owned_unknown_source(self):
        home = self.base / "codex-home"
        home.mkdir()
        config = home / "config.toml"
        config.write_text('model = "user-current-model"\nmodel_reasoning_effort = "xhigh"\n', encoding="utf-8")
        agent = home / "agents" / "design_engineer.toml"
        agent.parent.mkdir()
        agent.write_bytes(b"user modified agent: preserve exactly\n")
        design_source = home / "plugins" / "design-studio-source"
        (design_source / "agents").mkdir(parents=True)
        old_source_agent = design_source / "agents" / "design_engineer.toml"
        old_source_agent.write_bytes(b"user source instructions: preserve exactly\n")
        (design_source / ".design-studio-installed.json").write_text(json.dumps({"plugin": "design-studio@design-studio-personal", "files": []}))
        unknown = design_source / "user-note.txt"
        unknown.write_bytes(b"keep unknown")
        before = (config.read_bytes(), agent.read_bytes(), old_source_agent.read_bytes())
        with patch.object(installer.subprocess, "run", return_value=subprocess.CompletedProcess(["stub"], 0, "{}", "")), contextlib.redirect_stdout(io.StringIO()):
            installer.install_package(ROOT, home, "stub")
            installer.install_package(DESIGN, home, "stub", "design-studio", "design-studio-personal")
        self.assertEqual((config.read_bytes(), agent.read_bytes(), old_source_agent.read_bytes()), before)
        self.assertEqual(unknown.read_bytes(), b"keep unknown")
        self.assertEqual(json.loads((design_source / "plugin" / "hooks" / "hooks.json").read_text())["hooks"], {})


if __name__ == "__main__":
    WORK.mkdir(parents=True, exist_ok=True)
    unittest.main(verbosity=2)
