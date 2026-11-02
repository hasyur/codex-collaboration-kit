#!/usr/bin/env python3
"""Personal Board: local activity and explicit conclusions. Python 3.11+ stdlib only."""
from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import hashlib
import json
import mimetypes
import os
from pathlib import Path
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import time
import uuid
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
from http.server import BaseHTTPRequestHandler, HTTPServer

VERSION = "1.0.0"
def default_data():
    explicit = os.environ.get("PERSONAL_BOARD_DATA_DIR") or os.environ.get("DESIGN_STUDIO_DATA_DIR")
    if explicit:
        return Path(explicit).expanduser().resolve()
    base = Path.home() / "Documents" / "Codex"
    legacy = base / "design-studio-data"
    return legacy if (legacy / "studio.sqlite3").is_file() else base / "personal-board-data"


DEFAULT_DATA = default_data()
ASSETS = Path(__file__).resolve().parent.parent / "assets"
STATES = ("exploring", "waiting_user", "implementing", "self_test", "awaiting_review", "rework", "accepted", "blocked")
ACTORS = ("main", "engineering")
FILE_TYPES = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp", ".gif": "image/gif", ".txt": "text/plain", ".md": "text/plain", ".log": "text/plain", ".json": "text/plain"}
_CHILDREN = {}
ACTIVITY_SCHEMA = """
CREATE TABLE IF NOT EXISTS activity (
  id INTEGER PRIMARY KEY AUTOINCREMENT, event_key TEXT UNIQUE NOT NULL,
  scope_root TEXT NOT NULL, cwd TEXT NOT NULL, session_id TEXT NOT NULL,
  event_name TEXT NOT NULL, received_at TEXT NOT NULL,
  turn_id TEXT NOT NULL DEFAULT '', tool_name TEXT NOT NULL DEFAULT '',
  tool_use_id TEXT NOT NULL DEFAULT '', agent_id TEXT NOT NULL DEFAULT '',
  agent_type TEXT NOT NULL DEFAULT '', model TEXT NOT NULL DEFAULT '', exit_code INTEGER
);
CREATE INDEX IF NOT EXISTS activity_scope ON activity(scope_root,id DESC);
"""


def project_root(value):
    """Canonical existing absolute directory; never interpret a relative registration."""
    if not isinstance(value, str) or not value.strip() or len(value) > 4096:
        return None
    path = Path(value)
    if not path.is_absolute():
        return None
    try:
        path = path.resolve(strict=True)
        return os.path.normcase(str(path)) if path.is_dir() else None
    except (OSError, RuntimeError, ValueError):
        return None


def scope_key(value):
    if not isinstance(value, str) or not value.strip():
        return ""
    path = Path(value)
    if not path.is_absolute():
        return ""
    try:
        return os.path.normcase(str(path.resolve()))
    except (OSError, RuntimeError, ValueError):
        return ""


def inside_project(cwd, root):
    try:
        return os.path.commonpath((cwd, root)) == root
    except (ValueError, OSError):
        return False


def now():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def output(value):
    print(json.dumps(value, ensure_ascii=False, indent=2))


def valid_url(value):
    if value:
        parsed = urllib.parse.urlsplit(value)
        if parsed.scheme not in ("http", "https") or not parsed.netloc or parsed.username or parsed.password:
            raise ValueError("预览链接只允许无内嵌凭据的 http(s) URL")
        if any(ord(c) < 32 for c in value):
            raise ValueError("URL 不能含控制字符")
    return value


class Store:
    def __init__(self, directory, timeout=15):
        self.directory = Path(directory).expanduser().resolve()
        self.directory.mkdir(parents=True, exist_ok=True)
        (self.directory / "evidence").mkdir(exist_ok=True)
        self.db = sqlite3.connect(self.directory / "studio.sqlite3", timeout=timeout)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA foreign_keys=ON")
        self.db.executescript("""
        CREATE TABLE IF NOT EXISTS tasks (
          id TEXT PRIMARY KEY, project TEXT NOT NULL, project_path TEXT NOT NULL DEFAULT '',
          title TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', status TEXT NOT NULL,
          owner TEXT NOT NULL, preview_url TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL, revision INTEGER NOT NULL DEFAULT 1,
          test_status TEXT NOT NULL DEFAULT 'pending', test_revision INTEGER,
          test_summary TEXT NOT NULL DEFAULT '', review_status TEXT NOT NULL DEFAULT 'pending',
          review_note TEXT NOT NULL DEFAULT '', blocker TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS evidence (
          id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES tasks(id), revision INTEGER NOT NULL,
          kind TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL DEFAULT '',
          file_name TEXT NOT NULL DEFAULT '', mime TEXT NOT NULL DEFAULT '',
          url TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL, actor TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS events (
          id INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL REFERENCES tasks(id),
          created_at TEXT NOT NULL, actor TEXT NOT NULL, message TEXT NOT NULL
        );
        """)
        self.db.executescript(ACTIVITY_SCHEMA)
        self.db.commit()

    def task(self, task_id):
        row = self.db.execute("SELECT * FROM tasks WHERE id=?", (task_id,)).fetchone()
        if row is None:
            raise ValueError("任务不存在")
        return dict(row)

    def event(self, task_id, actor, message):
        self.db.execute("INSERT INTO events(task_id,created_at,actor,message) VALUES (?,?,?,?)", (task_id, now(), actor, message))

    def create(self, project, title, description="", project_path="", actor="main", preview_url=""):
        if not project.strip() or not title.strip():
            raise ValueError("项目名和任务标题不能为空")
        task_id, stamp = uuid.uuid4().hex, now()
        with self.db:
            self.db.execute("INSERT INTO tasks(id,project,project_path,title,description,status,owner,preview_url,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?)", (task_id, project, project_path, title, description, "exploring", actor, valid_url(preview_url), stamp, stamp))
            self.event(task_id, actor, "已登记任务，已保存明确目标")
        return self.task(task_id)

    def update(self, task_id, actor, **changes):
        if changes.get("status") == "accepted":
            raise ValueError("accepted 只能由 main 的 review approve 达成")
        if changes.get("status") == "awaiting_review":
            raise ValueError("awaiting_review 只能由通过 self-test 达成")
        if changes.get("status") is not None and changes["status"] not in STATES:
            raise ValueError("未知状态")
        if changes.get("preview_url") is not None:
            valid_url(changes["preview_url"])
        with self.db:
            self.db.execute("BEGIN IMMEDIATE")
            old = self.task(task_id)
            actual = {k: v for k, v in changes.items() if v is not None and v != old.get(k)}
            if any(k in actual for k in ("title", "description", "preview_url")) or actual.get("status") in ("implementing", "rework") or (old["status"] == "accepted" and actual.get("status") is not None):
                actual.update(revision=old["revision"] + 1, test_status="pending", test_revision=None, test_summary="", review_status="pending", review_note="")
                if old["status"] in ("accepted", "awaiting_review") and "status" not in actual:
                    actual["status"] = "implementing"
            actual.update(owner=actor, updated_at=now())
            self.db.execute("UPDATE tasks SET " + ",".join(k + "=?" for k in actual) + " WHERE id=?", (*actual.values(), task_id))
            message = changes.get("note") or ("状态：" + actual.get("status", old["status"]))
            self.event(task_id, actor, message)
            updated = self.task(task_id)
        return updated

    def evidence(self, task_id, actor, kind, title, text="", file=None, url="", revision=None):
        task = self.task(task_id)
        evidence_revision = task["revision"] if revision is None else revision
        if not text.strip() and not file and not url:
            raise ValueError("证据至少需要正文、文件或链接")
        valid_url(url)
        evidence_id = uuid.uuid4().hex
        filename, mime = "", ""
        if file:
            source = Path(file).expanduser().resolve(strict=True)
            if not source.is_file() or source.suffix.lower() not in FILE_TYPES:
                raise ValueError("仅支持登记 PNG/JPG/WebP/GIF 图片和 TXT/MD/LOG/JSON 文本文件")
            if source.stat().st_size > 12 * 1024 * 1024:
                raise ValueError("证据文件超过 12 MB")
            filename = evidence_id + source.suffix.lower()
            mime = FILE_TYPES[source.suffix.lower()]
            shutil.copyfile(source, self.directory / "evidence" / filename)
        with self.db:
            self.db.execute("INSERT INTO evidence VALUES (?,?,?,?,?,?,?,?,?,?,?)", (evidence_id, task_id, evidence_revision, kind, title, text, filename, mime, url, now(), actor))
            self.db.execute("UPDATE tasks SET updated_at=? WHERE id=? AND revision=?", (now(), task_id, evidence_revision))
            self.event(task_id, actor, "新增证据：" + title)
        return self.public_evidence(dict(self.db.execute("SELECT * FROM evidence WHERE id=?", (evidence_id,)).fetchone()))

    @staticmethod
    def public_evidence(item):
        item["file_url"] = "/evidence/" + item["id"] if item.pop("file_name", "") else ""
        return item

    def self_test(self, task_id, actor, result, evidence_id, summary):
        if not summary.strip():
            raise ValueError("核验需要说明结果")
        stale = ""
        with self.db:
            self.db.execute("BEGIN IMMEDIATE")
            task = self.task(task_id)
            proof = self.db.execute("SELECT * FROM evidence WHERE id=? AND task_id=?", (evidence_id, task_id)).fetchone()
            if not proof or proof["kind"] != "test" or not (proof["text"].strip() or proof["file_name"]):
                raise ValueError("核验必须关联当前版本的真实 test 核验文本/文件证据")
            if proof["revision"] != task["revision"]:
                stale = "第 " + str(proof["revision"]) + " 版核验" + ("通过" if result == "pass" else "失败") + "结果已过期（当前第 " + str(task["revision"]) + " 版）；已保留历史证据 " + evidence_id + "，未改变当前版本状态"
                self.event(task_id, actor, stale)
            else:
                status = "awaiting_review" if result == "pass" else "rework"
                test_status = "passed" if result == "pass" else "failed"
                finished_note = ("核验通过，等待主线程验收：" if result == "pass" else "核验失败，等待执行方修订：") + summary
                self.db.execute("UPDATE tasks SET status=?,owner=?,test_status=?,test_revision=?,test_summary=?,review_status='pending',review_note='',note=?,updated_at=? WHERE id=?", (status, "main" if result == "pass" else "engineering", test_status, task["revision"], summary, finished_note, now(), task_id))
                self.event(task_id, actor, "核验" + ("通过，等待主线程验收：" if result == "pass" else "失败，需要修复：") + summary)
        if stale:
            raise ValueError(stale)
        return self.task(task_id)

    def review(self, task_id, actor, decision, note):
        if actor != "main":
            raise ValueError("验收只能由 main 主线程显式执行；actor 是流程声明")
        if not note.strip():
            raise ValueError("验收必须填写具体意见")
        with self.db:
            self.db.execute("BEGIN IMMEDIATE")
            task = self.task(task_id)
            if task["status"] != "awaiting_review":
                raise ValueError("任务尚未等待验收")
            if task["test_status"] != "passed" or task["test_revision"] != task["revision"]:
                raise ValueError("当前版本未核验通过，无法验收")
            if decision == "approve":
                self.db.execute("UPDATE tasks SET status='accepted',owner='main',review_status='approved',review_note=?,updated_at=? WHERE id=?", (note, now(), task_id))
            else:
                self.db.execute("UPDATE tasks SET status='rework',owner='engineering',revision=revision+1,test_status='pending',test_revision=NULL,test_summary='',review_status='rejected',review_note=?,note=?,updated_at=? WHERE id=?", (note, "验收退回：" + note, now(), task_id))
            self.event(task_id, actor, ("验收通过：" if decision == "approve" else "验收退回：") + note)
        return self.task(task_id)

    def detail(self, task_id):
        task = self.task(task_id)
        task["evidence"] = [self.public_evidence(dict(x)) for x in self.db.execute("SELECT * FROM evidence WHERE task_id=? ORDER BY created_at DESC,rowid DESC", (task_id,))]
        task["events"] = [dict(x) for x in self.db.execute("SELECT * FROM events WHERE task_id=? ORDER BY id DESC LIMIT 60", (task_id,))]
        return task

    def listing(self, project=None, scope=None):
        query, values = "SELECT * FROM tasks", ()
        if project:
            query += " WHERE project=?"
            values = (project,)
        rows = [dict(x) for x in self.db.execute(query + " ORDER BY updated_at DESC,rowid DESC", values)]
        for row in rows:
            row["scope_root"] = scope_key(row["project_path"])
        return [row for row in rows if scope is None or row["scope_root"] == scope]

    def projects(self):
        projects = {}
        for row in self.db.execute("SELECT project,project_path FROM tasks"):
            root = scope_key(row["project_path"])
            item = projects.setdefault(root, {"id": root or "__unscoped__", "root": root, "aliases": set(), "task_count": 0, "activity_count": 0})
            item["aliases"].add(row["project"])
            item["task_count"] += 1
        for row in self.db.execute("SELECT scope_root,count(*) FROM activity GROUP BY scope_root"):
            root = row[0]
            item = projects.setdefault(root, {"id": root or "__unscoped__", "root": root, "aliases": set(), "task_count": 0, "activity_count": 0})
            item["activity_count"] += row[1]
        result = []
        for item in projects.values():
            item["aliases"] = sorted(item["aliases"])
            item["name"] = " / ".join(item["aliases"]) or (Path(item["root"]).name if item["root"] else "未指定目录")
            result.append(item)
        return sorted(result, key=lambda item: (item["name"].casefold(), item["root"]))

    def activities(self, project=None, scope=None):
        projects = {item["root"]: item for item in self.projects()}
        allowed = [root for root,item in projects.items() if (scope is None or root == scope) and (not project or project in item["aliases"])]
        if not allowed:
            return []
        rows = self.db.execute("SELECT * FROM activity WHERE scope_root IN (" + ",".join("?" for _ in allowed) + ") ORDER BY received_at DESC,id DESC LIMIT 50", allowed)
        result = []
        for row in rows:
            value = dict(row)
            value.pop("event_key")
            item = projects[value["scope_root"]]
            value["projects"] = item["aliases"] or [item["name"]]
            result.append(value)
        return result


def read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def atomic_json(path, value):
    path = Path(path)
    temporary = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")
    os.replace(temporary, path)


def fingerprint(directory):
    return hashlib.sha256(str(Path(directory).resolve()).encode()).hexdigest()[:24]


def service_status(directory):
    record = read_json(Path(directory) / "run.json")
    if not record or not isinstance(record.get("port"), int) or not (1 <= record["port"] <= 65535):
        return {"running": False, "reason": "服务未运行"}
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open("http://127.0.0.1:" + str(record["port"]) + "/health", timeout=1) as response:
            health = json.load(response)
        if health.get("instance") == record.get("instance") and health.get("data_fingerprint") == fingerprint(directory) and health.get("service") in ("personal-board", "design-studio"):
            return {"running": True, "url": "http://127.0.0.1:" + str(record["port"]), **record}
    except (OSError, ValueError, urllib.error.URLError):
        pass
    return {"running": False, "reason": "上次服务记录不再响应；不会停止其他进程"}


@contextlib.contextmanager
def start_lock(directory):
    directory.mkdir(parents=True, exist_ok=True)
    stream = open(directory / "start.lock", "a+b")
    if stream.tell() == 0:
        stream.write(b"0")
        stream.flush()
    stream.seek(0)
    try:
        if os.name == "nt":
            import msvcrt
            msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(stream, fcntl.LOCK_EX)
        yield
    finally:
        stream.seek(0)
        if os.name == "nt":
            msvcrt.locking(stream.fileno(), msvcrt.LK_UNLCK, 1)
        else:
            fcntl.flock(stream, fcntl.LOCK_UN)
        stream.close()


def start_service(directory, port, open_browser=False):
    directory = Path(directory).resolve()
    with start_lock(directory):
        current = service_status(directory)
        if current["running"]:
            if current.get("service") == "design-studio":
                raise ValueError("旧Design Studio看板仍在运行；请先stop再start使用Personal Board，数据保留。")
            if open_browser:
                webbrowser.open(current["url"])
            return current
        instance = uuid.uuid4().hex
        command = [sys.executable, str(Path(__file__).resolve()), "--data-dir", str(directory), "_serve", "--port", str(port), "--instance", instance]
        options = {"stdin": subprocess.DEVNULL, "cwd": str(Path(__file__).parent)}
        if os.name == "nt":
            options["creationflags"] = subprocess.CREATE_NO_WINDOW | subprocess.DETACHED_PROCESS
        else:
            options["start_new_session"] = True
        with open(directory / "service.log", "ab") as log:
            child = subprocess.Popen(command, stdout=log, stderr=log, **options)
        _CHILDREN[instance] = child
        for _ in range(80):
            current = service_status(directory)
            if current["running"] and current.get("instance") == instance:
                if open_browser:
                    webbrowser.open(current["url"])
                return current
            if child.poll() is not None:
                _CHILDREN.pop(instance, None)
                raise ValueError("服务启动失败（可能端口被占用），查看 " + str(directory / "service.log"))
            time.sleep(.1)
        atomic_json(directory / "stop-request.json", {"instance": instance})
        raise ValueError("服务未在 8 秒内就绪，已发送该实例停止请求；查看 service.log")


def stop_service(directory):
    current = service_status(directory)
    if not current["running"]:
        return current
    # Stop through a data-directory request validated against this service instance.
    # Never kill a PID: stale metadata cannot terminate unrelated processes.
    atomic_json(Path(directory) / "stop-request.json", {"instance": current["instance"]})
    for _ in range(40):
        if not service_status(directory)["running"]:
            child = _CHILDREN.get(current["instance"])
            if child:
                try:
                    child.wait(timeout=2)
                    _CHILDREN.pop(current["instance"], None)
                except subprocess.TimeoutExpired:
                    pass
            return {"running": False, "reason": "本地看板已停止，任务数据已保留"}
        time.sleep(.1)
    raise ValueError("停止请求尚未完成；未强制结束任何进程")


def serve(directory, port, instance):
    directory = Path(directory).resolve()
    store = Store(directory)
    record = {"service": "personal-board", "instance": instance, "pid": os.getpid(), "port": port, "started_at": now()}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def send(self, code, payload, content_type="application/json; charset=utf-8"):
            if isinstance(payload, (dict, list)):
                payload = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            elif isinstance(payload, str):
                payload = payload.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(payload)

        def trusted(self):
            allowed = {"127.0.0.1:" + str(record["port"]), "localhost:" + str(record["port"])}
            host = self.headers.get("Host", "").lower()
            origin = self.headers.get("Origin")
            return host in allowed and (not origin or origin in {"http://" + host})

        def do_GET(self):
            if not self.trusted():
                return self.send(403, {"error": "仅允许同源 loopback 请求"})
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            try:
                if path == "/health":
                    return self.send(200, {**record, "data_fingerprint": fingerprint(directory)})
                if path == "/api/status":
                    return self.send(200, {"version": VERSION, "server_time": now(), "started_at": record["started_at"], "read_only": True})
                if path == "/api/projects":
                    return self.send(200, {"projects": store.projects(), "server_time": now()})
                if path == "/api/tasks":
                    project = urllib.parse.parse_qs(parsed.query).get("project", [None])[0]
                    return self.send(200, {"tasks": store.listing(project, urllib.parse.parse_qs(parsed.query, keep_blank_values=True).get("scope", [None])[0]), "server_time": now()})
                if path == "/api/activity":
                    project = urllib.parse.parse_qs(parsed.query).get("project", [None])[0]
                    return self.send(200, {"activity": store.activities(project, urllib.parse.parse_qs(parsed.query, keep_blank_values=True).get("scope", [None])[0]), "server_time": now(), "order": "received", "live_hook_validation": "requires_trusted_session"})
                if re.fullmatch(r"/api/tasks/[a-f0-9]{32}", path):
                    return self.send(200, store.detail(path.rsplit("/", 1)[1]))
                if re.fullmatch(r"/evidence/[a-f0-9]{32}", path):
                    row = store.db.execute("SELECT file_name,mime FROM evidence WHERE id=?", (path.rsplit("/", 1)[1],)).fetchone()
                    if row and row["file_name"]:
                        proof = (directory / "evidence" / row["file_name"]).resolve()
                        if proof.parent == (directory / "evidence").resolve() and proof.is_file():
                            return self.send(200, proof.read_bytes(), row["mime"] + ("; charset=utf-8" if row["mime"].startswith("text/") else ""))
                assets = {"/": ("index.html", "text/html"), "/app.js": ("app.js", "application/javascript"), "/style.css": ("style.css", "text/css")}
                if path in assets:
                    name, mime = assets[path]
                    return self.send(200, (ASSETS / name).read_bytes(), mime + "; charset=utf-8")
                return self.send(404, {"error": "页面或证据不存在"})
            except ValueError as exc:
                return self.send(404, {"error": str(exc)})

        def do_HEAD(self):
            self.do_GET()

        def do_POST(self):
            self.send(405, {"error": "HTTP 看板只读；状态写入请使用 CLI"})

        do_PUT = do_PATCH = do_DELETE = do_OPTIONS = do_POST

    class LocalServer(HTTPServer):
        allow_reuse_address = os.name != "nt"

        def server_bind(self):
            if os.name == "nt":
                self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            super().server_bind()

    server = LocalServer(("127.0.0.1", port), Handler)
    server.timeout = .5
    record["port"] = server.server_port
    atomic_json(directory / "run.json", record)
    try:
        while True:
            request = read_json(directory / "stop-request.json")
            if request and request.get("instance") == instance:
                break
            server.handle_request()
    finally:
        server.server_close()
        store.db.close()
        if (read_json(directory / "run.json") or {}).get("instance") == instance:
            (directory / "run.json").unlink(missing_ok=True)
        if (read_json(directory / "stop-request.json") or {}).get("instance") == instance:
            (directory / "stop-request.json").unlink(missing_ok=True)


def parser():
    root = argparse.ArgumentParser(description="Personal Board 个人跨项目本地看板")
    root.add_argument("--data-dir", default=str(DEFAULT_DATA), help="所有项目共用的数据目录")
    commands = root.add_subparsers(dest="command", required=True)
    start = commands.add_parser("start")
    start.add_argument("--port", type=int, default=43821)
    start.add_argument("--open", action="store_true")
    commands.add_parser("status")
    commands.add_parser("stop")
    internal = commands.add_parser("_serve", help=argparse.SUPPRESS)
    internal.add_argument("--port", type=int, required=True)
    internal.add_argument("--instance", required=True)
    create = commands.add_parser("create")
    create.add_argument("--project", required=True)
    create.add_argument("--project-path", default="")
    create.add_argument("--title", required=True)
    create.add_argument("--description", default="")
    create.add_argument("--preview-url", default="")
    create.add_argument("--actor", choices=ACTORS, default="main")
    update = commands.add_parser("update")
    update.add_argument("task_id")
    update.add_argument("--actor", choices=ACTORS, required=True)
    update.add_argument("--status", choices=STATES)
    for name in ("title", "description", "preview-url", "note", "blocker"):
        update.add_argument("--" + name)
    evidence = commands.add_parser("evidence")
    evidence.add_argument("task_id")
    evidence.add_argument("--actor", choices=ACTORS, required=True)
    evidence.add_argument("--kind", choices=("test", "screenshot", "preview", "note"), default="note")
    evidence.add_argument("--title", required=True)
    evidence.add_argument("--text", default="")
    evidence.add_argument("--file")
    evidence.add_argument("--url", default="")
    test = commands.add_parser("self-test", aliases=["verify"])
    test.add_argument("task_id")
    test.add_argument("--actor", choices=ACTORS, default="engineering")
    test.add_argument("--result", choices=("pass", "fail"))
    test.add_argument("--evidence")
    test.add_argument("--summary", required=True)
    test.add_argument("--command-json", help="无 shell 执行的命令数组；自动保存输出与退出码")
    test.add_argument("--cwd")
    test.add_argument("--timeout", type=int, default=300)
    review = commands.add_parser("review")
    review.add_argument("task_id")
    review.add_argument("decision", choices=("approve", "reject"))
    review.add_argument("--actor", choices=ACTORS, required=True)
    review.add_argument("--note", required=True)
    listing = commands.add_parser("list")
    listing.add_argument("--project")
    detail = commands.add_parser("show")
    detail.add_argument("task_id")
    return root


def main(argv=None):
    args = parser().parse_args(argv)
    directory = Path(args.data_dir).expanduser().resolve()
    try:
        if args.command == "start":
            output(start_service(directory, args.port, args.open))
        elif args.command == "status":
            output(service_status(directory))
        elif args.command == "stop":
            output(stop_service(directory))
        elif args.command == "_serve":
            serve(directory, args.port, args.instance)
        else:
            store = Store(directory)
            if args.command == "create":
                output(store.create(args.project, args.title, args.description, args.project_path, args.actor, args.preview_url))
            elif args.command == "update":
                output(store.update(args.task_id, args.actor, **{key: getattr(args, key) for key in ("status", "title", "description", "preview_url", "note", "blocker")}))
            elif args.command == "evidence":
                output(store.evidence(args.task_id, args.actor, args.kind, args.title, args.text, args.file, args.url))
            elif args.command in ("self-test", "verify"):
                result, proof = args.result, args.evidence
                if args.command_json:
                    command = json.loads(args.command_json)
                    if not isinstance(command, list) or not command or not all(isinstance(x, str) for x in command):
                        raise ValueError("command-json 必须是非空字符串数组")
                    starting_task = store.update(args.task_id, args.actor, status="self_test", note="正在执行真实核验：" + " ".join(command))
                    tested_revision = starting_task["revision"]
                    try:
                        completed = subprocess.run(command, cwd=args.cwd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=args.timeout)
                        code, stdout, stderr = completed.returncode, completed.stdout, completed.stderr
                    except subprocess.TimeoutExpired as exc:
                        code, stdout, stderr = -1, str(exc.stdout or ""), "核验超时：" + str(args.timeout) + " 秒"
                    except OSError as exc:
                        code, stdout, stderr = -1, "", "核验启动失败：" + str(exc)
                    text = json.dumps({"command": command, "cwd": args.cwd, "tested_revision": tested_revision, "exit_code": code, "stdout": stdout, "stderr": stderr}, ensure_ascii=False, indent=2)
                    proof = store.evidence(args.task_id, args.actor, "test", "第 " + str(tested_revision) + " 版命令核验结果", text, revision=tested_revision)["id"]
                    result = "pass" if code == 0 else "fail"
                if not result or not proof:
                    raise ValueError("请提供 command-json，或 result + evidence")
                value = store.self_test(args.task_id, args.actor, result, proof, args.summary)
                output(value)
                if result == "fail":
                    return 1
            elif args.command == "review":
                output(store.review(args.task_id, args.actor, args.decision, args.note))
            elif args.command == "list":
                output(store.listing(args.project))
            elif args.command == "show":
                output(store.detail(args.task_id))
            store.db.close()
        return 0
    except (ValueError, OSError, sqlite3.Error) as exc:
        output({"error": str(exc)})
        return 2


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    raise SystemExit(main())
