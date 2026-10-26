"""Behavioral checks in an isolated temporary data directory; no global install."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "plugin" / "skills" / "personal-board" / "scripts" / "personal_board.py"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


studio = load("design_studio", SCRIPT)
installer = load("design_studio_installer", ROOT / "install.py")


class DataTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="studio-", dir=str(ROOT.parents[1] / "work" / "personal-board-split"))
        self.directory = Path(self.temp.name)
        self.store = studio.Store(self.directory)
        self.task = self.store.create("项目 A", "代表页", "确定布局")

    def tearDown(self):
        self.store.db.close()
        self.temp.cleanup()

    def proof(self, task_id=None):
        return self.store.evidence(task_id or self.task["id"], "engineering", "test", "真实命令输出", "python test.py\nexit_code=0\nchecks passed")["id"]

    def test_projects_share_storage_and_filter_without_bleeding(self):
        second = self.store.create("项目 B", "不同任务")
        self.assertEqual(len(self.store.listing()), 2)
        self.assertEqual([x["id"] for x in self.store.listing("项目 B")], [second["id"]])
        self.store.db.close()
        self.store = studio.Store(self.directory)
        self.assertEqual(self.store.task(self.task["id"])["project"], "项目 A")

    def test_workflow_rejects_skips_and_wrong_reviewer(self):
        for state in ("accepted", "awaiting_review"):
            with self.assertRaises(ValueError):
                self.store.update(self.task["id"], "engineering", status=state)
        with self.assertRaises(ValueError):
            self.store.review(self.task["id"], "main", "approve", "未测试")
        proof = self.proof()
        self.store.self_test(self.task["id"], "engineering", "pass", proof, "覆盖响应和布局")
        with self.assertRaises(ValueError):
            self.store.review(self.task["id"], "engineering", "approve", "工程不能审美验收")
        with self.assertRaises(ValueError):
            self.store.review(self.task["id"], "main", "approve", "")
        accepted = self.store.review(self.task["id"], "main", "approve", "实际预览与证据复核通过")
        self.assertEqual(accepted["status"], "accepted")
        self.assertEqual(accepted["review_status"], "approved")

    def test_rework_invalidates_old_proof_and_acceptance(self):
        proof = self.proof()
        self.store.self_test(self.task["id"], "engineering", "pass", proof, "首次通过")
        rejected = self.store.review(self.task["id"], "main", "reject", "修复窄屏间距")
        self.assertEqual(rejected["test_status"], "pending")
        self.assertEqual(rejected["owner"], "engineering")
        self.assertEqual(rejected["note"], "验收退回：修复窄屏间距")
        with self.assertRaises(ValueError):
            self.store.self_test(self.task["id"], "engineering", "pass", proof, "旧证据不能复用")
        new_proof = self.proof()
        self.store.self_test(self.task["id"], "engineering", "pass", new_proof, "返工通过")
        self.store.review(self.task["id"], "main", "approve", "修复确认")
        changed = self.store.update(self.task["id"], "engineering", description="增加新的交互")
        self.assertEqual(changed["status"], "implementing")
        self.assertEqual(changed["review_note"], "")
        self.assertEqual(changed["test_status"], "pending")

    def test_failures_blockers_and_command_failure_are_visible(self):
        proof = self.proof()
        failed = self.store.self_test(self.task["id"], "engineering", "fail", proof, "断言失败")
        self.assertEqual((failed["status"], failed["owner"], failed["test_status"]), ("rework", "engineering", "failed"))
        self.store.update(self.task["id"], "engineering", status="blocked", blocker="等待选择方向")
        self.assertEqual(self.store.detail(self.task["id"])["blocker"], "等待选择方向")
        command = [sys.executable, str(SCRIPT), "--data-dir", str(self.directory), "self-test", self.task["id"], "--command-json", json.dumps([sys.executable, "-c", "import sys; print('actual failure'); sys.exit(4)"]), "--summary", "执行失败路径"]
        completed = subprocess.run(command, capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(completed.returncode, 1, completed.stderr)
        actual = self.store.detail(self.task["id"])
        self.assertEqual(actual["test_status"], "failed")
        proof = json.loads(actual["evidence"][0]["text"])
        self.assertEqual(proof["exit_code"], 4)
        self.assertIn("actual failure", proof["stdout"])

    def test_real_command_success_records_output_and_awaits_main(self):
        command = [sys.executable, str(SCRIPT), "--data-dir", str(self.directory), "self-test", self.task["id"], "--command-json", json.dumps([sys.executable, "-c", "print('actual success')"]), "--summary", "真实命令通过"]
        completed = subprocess.run(command, capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        actual = self.store.detail(self.task["id"])
        self.assertEqual((actual["status"], actual["owner"]), ("awaiting_review", "main"))
        self.assertIn("actual success", actual["evidence"][0]["text"])

    def test_concurrent_revision_change_keeps_old_command_result_out_of_new_version(self):
        ready, release = self.directory / "test-started", self.directory / "test-release"
        blocking = self.directory / "blocked_command.py"
        blocking.write_text("import pathlib,time,sys\nready,release=map(pathlib.Path,sys.argv[1:])\nready.write_text('started')\ndeadline=time.monotonic()+15\nwhile not release.exists():\n if time.monotonic()>deadline: raise TimeoutError('test release missing')\n time.sleep(.02)\nprint('old revision test actually passed')\n", encoding="utf-8")
        base = [sys.executable, str(SCRIPT), "--data-dir", str(self.directory)]
        command = base + ["self-test", self.task["id"], "--command-json", json.dumps([sys.executable, str(blocking), str(ready), str(release)]), "--summary", "旧版本长任务"]
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8")
        try:
            deadline = time.monotonic() + 8
            while not ready.exists() and time.monotonic() < deadline:
                if process.poll() is not None:
                    break
                time.sleep(.02)
            self.assertTrue(ready.exists(), "real subprocess did not begin its test")
            running = self.store.task(self.task["id"])
            self.assertEqual(running["status"], "self_test")
            updated = subprocess.run(base + ["update", self.task["id"], "--actor", "engineering", "--status", "implementing", "--description", "已进入新的实现版本", "--note", "新版实现正在进行"], capture_output=True, text=True, encoding="utf-8")
            self.assertEqual(updated.returncode, 0, updated.stdout + updated.stderr)
            before_completion = self.store.task(self.task["id"])
            self.assertGreater(before_completion["revision"], running["revision"])
            release.write_text("continue", encoding="utf-8")
            stdout, stderr = process.communicate(timeout=8)
            self.assertEqual(process.returncode, 2, stdout + stderr)
            self.assertIn("结果已过期", json.loads(stdout)["error"])
            self.assertEqual(self.store.task(self.task["id"]), before_completion)
            detail = self.store.detail(self.task["id"])
            proof = detail["evidence"][0]
            self.assertEqual(proof["revision"], running["revision"])
            recorded = json.loads(proof["text"])
            self.assertEqual(recorded["tested_revision"], running["revision"])
            self.assertEqual(recorded["exit_code"], 0)
            self.assertIn("old revision test actually passed", recorded["stdout"])
            self.assertIn("结果已过期", detail["events"][0]["message"])
            with self.assertRaises(ValueError):
                self.store.review(self.task["id"], "main", "approve", "旧命令无法通过新版本验收")
        finally:
            release.write_text("continue", encoding="utf-8")
            if process.poll() is None:
                process.communicate(timeout=20)

    def test_evidence_is_copied_and_urls_are_constrained(self):
        source = self.directory / "report.txt"
        source.write_text("real evidence <script>test</script>", encoding="utf-8")
        evidence = self.store.evidence(self.task["id"], "engineering", "test", "日志", file=source)
        source.unlink()
        self.assertTrue(evidence["file_url"].startswith("/evidence/"))
        self.assertEqual(len(list((self.directory / "evidence").iterdir())), 1)
        for value in ("javascript:alert(1)", "file:///C:/secret.txt", "https://user:password@example.com", "data:text/html,hello"):
            with self.assertRaises(ValueError):
                self.store.evidence(self.task["id"], "main", "preview", "非法链接", url=value)
        html = self.directory / "unsafe.html"
        html.write_text("<script>alert(1)</script>")
        with self.assertRaises(ValueError):
            self.store.evidence(self.task["id"], "main", "note", "不可服务html", file=html)


class HttpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="http-", dir=str(ROOT.parents[1] / "work" / "personal-board-split"))
        cls.directory = Path(cls.temp.name)
        cls.store = studio.Store(cls.directory)
        cls.task = cls.store.create("HTTP 安全测试", "<img src=x onerror=alert(1)>", "<script>window.injected=true</script>")
        text = cls.directory / "registered.txt"
        text.write_text("registered text", encoding="utf-8")
        cls.proof = cls.store.evidence(cls.task["id"], "main", "test", "已登记文本", file=text)
        cls.current = studio.start_service(cls.directory, 0)
        cls.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    @classmethod
    def tearDownClass(cls):
        studio.stop_service(cls.directory)
        cls.store.db.close()
        # On Windows the process can take a moment to release SQLite handles after health stops.
        for _ in range(20):
            try:
                cls.temp.cleanup()
                break
            except PermissionError:
                time.sleep(.1)

    def fetch(self, path, **kwargs):
        request = urllib.request.Request(self.current["url"] + path, **kwargs)
        try:
            response = self.opener.open(request, timeout=3)
        except urllib.error.HTTPError as exc:
            response = exc
        with response:
            return response.status, response.headers, response.read()

    def test_read_only_routes_headers_and_safe_registered_files(self):
        code, headers, body = self.fetch("/api/tasks")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["tasks"][0]["title"], self.task["title"])
        self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
        self.assertIn("script-src 'self'", headers["Content-Security-Policy"])
        self.assertIsNone(headers.get("Access-Control-Allow-Origin"))
        self.assertEqual(self.fetch("/")[0], 200)
        self.assertEqual(self.fetch(self.proof["file_url"])[2], b"registered text")
        self.assertEqual(self.fetch("/api/tasks", method="POST", data=b"{}")[0], 405)
        self.assertEqual(self.store.task(self.task["id"])["status"], "exploring")

    def test_path_host_and_origin_rejections(self):
        for path in ("/missing", "/../../studio.sqlite3", "/evidence/../../studio.sqlite3", "/evidence/%2e%2e%2fregistered.txt", "/evidence/" + "0" * 32, "/api/tasks/" + "0" * 32):
            self.assertEqual(self.fetch(path)[0], 404, path)
        self.assertEqual(self.fetch("/api/tasks", headers={"Host": "evil.example"})[0], 403)
        self.assertEqual(self.fetch("/api/tasks", headers={"Origin": "https://evil.example"})[0], 403)
        self.assertEqual(self.fetch("/api/tasks", headers={"Origin": self.current["url"]})[0], 200)

    def test_repeated_start_reuses_instance_and_persistence_survives_restart(self):
        repeated = studio.start_service(self.directory, 0)
        self.assertEqual(repeated["instance"], self.current["instance"])
        self.assertEqual(repeated["pid"], self.current["pid"])
        stopped = studio.stop_service(self.directory)
        self.assertFalse(stopped["running"])
        type(self).current = studio.start_service(self.directory, 0)
        self.assertNotEqual(self.current["instance"], repeated["instance"])
        self.assertEqual(json.loads(self.fetch("/api/tasks")[2])["tasks"][0]["id"], self.task["id"])

    def test_stale_metadata_never_stops_unrelated_service(self):
        class Other(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"service":"other-app"}')
            def log_message(self, *args):
                pass
        other = HTTPServer(("127.0.0.1", 0), Other)
        thread = threading.Thread(target=other.serve_forever, daemon=True)
        thread.start()
        separate = self.directory / "stale"
        separate.mkdir()
        studio.atomic_json(separate / "run.json", {"port": other.server_port, "pid": self.current["pid"], "instance": "stale"})
        try:
            self.assertFalse(studio.stop_service(separate)["running"])
            self.assertFalse((separate / "stop-request.json").exists())
            with self.opener.open("http://127.0.0.1:" + str(other.server_port) + "/health") as response:
                self.assertEqual(json.load(response)["service"], "other-app")
            original_record = (separate / "run.json").read_bytes()
            with self.assertRaises(ValueError):
                studio.start_service(separate, other.server_port)
            self.assertEqual((separate / "run.json").read_bytes(), original_record)
            with self.opener.open("http://127.0.0.1:" + str(other.server_port) + "/health") as response:
                self.assertEqual(response.status, 200)
        finally:
            other.shutdown()
            other.server_close()
            thread.join(timeout=2)



if __name__ == "__main__":
    (ROOT.parents[1] / "work" / "personal-board-split").mkdir(parents=True, exist_ok=True)
    unittest.main(verbosity=2)
