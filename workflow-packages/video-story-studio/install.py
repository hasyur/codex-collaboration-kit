#!/usr/bin/env python3
"""Local package registration via Codex CLI. Never writes models, agents or hook trust."""
import argparse
import datetime
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

SOURCE = Path(__file__).resolve().parent


def plan(source, codex_home, name="video-story-studio", marketplace="video-story-studio-personal"):
    target = codex_home / "plugins" / (name + "-source")
    return {"source": str(source), "personal_source": str(target), "plugin": name + "@" + marketplace, "commands": [["codex", "plugin", "marketplace", "add", str(target), "--json"], ["codex", "plugin", "add", name + "@" + marketplace, "--json"]], "preserved": "现有models、agents、其他Hooks与信任记录、数据和未知文件"}


def files(source):
    return [file for file in source.rglob("*") if file.is_file() and "__pycache__" not in file.parts and file.relative_to(source).parts[0] != "agents" and not file.name.endswith("-installed.json")]


def install_package(source, codex_home, executable, name="video-story-studio", marketplace="video-story-studio-personal"):
    source = Path(source).resolve()
    details = plan(source, codex_home, name, marketplace)
    target = Path(details["personal_source"])
    marker_file = target / ("." + name + "-installed.json")
    if target.exists():
        try:
            marker = json.loads(marker_file.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            marker = {}
        if marker.get("plugin") != details["plugin"]:
            raise ValueError("目标source不属于本插件，保留原文件：" + str(target))
    config = codex_home / "config.toml"
    before = config.read_bytes() if config.exists() else None
    backup = codex_home / "video-story-studio-backups" / (datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f") + "-" + name)
    if before is not None:
        backup.mkdir(parents=True, exist_ok=True)
        (backup / "config.toml").write_bytes(before)
    changed = []
    package_files = files(source)
    for file in package_files:
        relative = file.relative_to(source)
        destination = target / relative
        data = file.read_bytes()
        if destination.is_file() and destination.read_bytes() == data:
            continue
        if destination.exists():
            saved = backup / "source" / relative
            saved.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(destination, saved)
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)
        changed.append(str(relative))
    marker_file.write_text(json.dumps({"plugin": details["plugin"], "files": [str(file.relative_to(source)) for file in package_files]}, ensure_ascii=False, indent=2), encoding="utf-8")
    env = dict(os.environ)
    env["CODEX_HOME"] = str(codex_home)
    results = []
    for command in details["commands"]:
        result = subprocess.run([executable, *command[1:]], env=env, capture_output=True, text=True, encoding="utf-8", errors="replace")
        results.append({"command": command, "exit_code": result.returncode, "stdout": result.stdout, "stderr": result.stderr})
        if result.returncode:
            raise ValueError("CLI安装未完成；备份=" + str(backup) + "; " + result.stdout + result.stderr)
    if before == (config.read_bytes() if config.exists() else None):
        (backup / "config.toml").unlink(missing_ok=True)
    if backup.exists() and not any(backup.iterdir()):
        backup.rmdir()
    return {"installed": True, "plugin": details["plugin"], "personal_source": str(target), "files_changed": changed, "backup": str(backup) if backup.exists() else None, "cli": results, "hook_trust": "未修改；本插件显式注册空Hooks"}


def uninstall_package(codex_home, executable, name="video-story-studio", marketplace="video-story-studio-personal"):
    config = codex_home / "config.toml"
    before = config.read_bytes() if config.exists() else None
    backup = codex_home / "video-story-studio-backups" / (datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f") + "-uninstall-" + name)
    if before is not None:
        backup.mkdir(parents=True, exist_ok=True)
        (backup / "config.toml").write_bytes(before)
    env = dict(os.environ)
    env["CODEX_HOME"] = str(codex_home)
    for command in ([executable, "plugin", "remove", name + "@" + marketplace, "--json"], [executable, "plugin", "marketplace", "remove", marketplace, "--json"]):
        completed = subprocess.run(command, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if completed.returncode:
            raise ValueError("CLI移除未完成，数据/source/agents均保留：" + completed.stdout + completed.stderr)
    if before == (config.read_bytes() if config.exists() else None):
        (backup / "config.toml").unlink(missing_ok=True)
    return {"uninstalled": True, "plugin": name + "@" + marketplace, "preserved": "数据、source、agents、其他Hooks与现有信任记录"}


def main(source=SOURCE, name="video-story-studio", marketplace="video-story-studio-personal"):
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=name + " 个人插件安装器；默认仅输出计划")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--install", action="store_true")
    mode.add_argument("--uninstall", action="store_true")
    mode.add_argument("--plan", action="store_true")
    parser.add_argument("--codex-home", default=os.environ.get("CODEX_HOME", str(Path.home() / ".codex")))
    parser.add_argument("--codex")
    args = parser.parse_args()
    home = Path(args.codex_home).expanduser().resolve()
    try:
        executable = args.codex or shutil.which("codex")
        if not args.install and not args.uninstall:
            result = plan(Path(source), home, name, marketplace)
        elif not executable:
            raise ValueError("找不到Codex CLI，未改配置")
        elif args.uninstall:
            result = uninstall_package(home, executable, name, marketplace)
        else:
            result = install_package(Path(source), home, executable, name, marketplace)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except (ValueError, OSError) as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
