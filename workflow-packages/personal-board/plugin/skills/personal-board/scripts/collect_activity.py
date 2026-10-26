#!/usr/bin/env python3
"""Fail-open hook collector. Never print, retain raw payloads, or mutate task conclusions."""
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import uuid

TOOL_EVENTS = {"PreToolUse", "PostToolUse"}
EVENTS = TOOL_EVENTS | {"SubagentStart", "SubagentStop", "Stop", "Interrupt"}
MAX_PAYLOAD = 2 * 1024 * 1024


def identifier(value):
    return value if isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_.:/@+\-]{1,200}", value) else ""


def collect(payload, directory):
    if not isinstance(payload, dict) or payload.get("hook_event_name") not in EVENTS:
        return
    # Import from our installed sibling, independent of hook cwd or cache path.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from personal_board import ACTIVITY_SCHEMA, Store, default_data, inside_project, project_root
    session = identifier(payload.get("session_id"))
    cwd = project_root(payload.get("cwd"))
    database = Path(directory).expanduser().resolve() / "studio.sqlite3"
    if not session or not cwd:
        return
    store = Store(directory, timeout=.15)
    db = store.db
    try:
        roots = {root for row in db.execute("SELECT DISTINCT project_path FROM tasks") if (root := project_root(row[0]))}
        matches = [root for root in roots if inside_project(cwd, root)]
        # Nested registered projects have their own scope. Same-root tasks share activity.
        scope = max(matches, key=lambda root: len(Path(root).parts)) if matches else cwd
        name = payload["hook_event_name"]
        turn = identifier(payload.get("turn_id"))
        tool = identifier(payload.get("tool_name")) if name in TOOL_EVENTS else ""
        tool_id = identifier(payload.get("tool_use_id")) if name in TOOL_EVENTS else ""
        agent_id = identifier(payload.get("agent_id")) if name in ("SubagentStart", "SubagentStop") else ""
        agent_type = identifier(payload.get("agent_type")) if agent_id else ""
        model = identifier(payload.get("model"))
        response = payload.get("tool_response") if name == "PostToolUse" else None
        exit_code = response.get("exit_code") if isinstance(response, dict) else None
        if type(exit_code) is not int or not (-2147483648 <= exit_code <= 2147483647):
            exit_code = None
        identity = tool_id if name in TOOL_EVENTS else agent_id if name.startswith("Subagent") else turn
        event_key = hashlib.sha256(json.dumps([session, cwd, name, turn, identity], separators=(",", ":")).encode()).hexdigest() if identity else uuid.uuid4().hex
        received = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds")
        with db:
            db.executescript(ACTIVITY_SCHEMA)
            db.execute("INSERT OR IGNORE INTO activity(event_key,scope_root,cwd,session_id,event_name,received_at,turn_id,tool_name,tool_use_id,agent_id,agent_type,model,exit_code) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", (event_key, scope, cwd, session, name, received, turn, tool, tool_id, agent_id, agent_type, model, exit_code))
    finally:
        db.close()


def main():
    try:
        raw = sys.stdin.buffer.read(MAX_PAYLOAD + 1)
        if len(raw) > MAX_PAYLOAD:
            return
        payload = json.loads(raw)
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from personal_board import default_data
        directory = str(default_data())
        collect(payload, directory)
    except Exception:
        pass


if __name__ == "__main__":
    main()
