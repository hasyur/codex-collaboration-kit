"""Isolated installer checks; CLI registration is mocked, no real configuration changes."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('video_story_studio_installer', ROOT / 'install.py')
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='video-story-studio-install-')
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name) / 'codex home'
        self.home.mkdir()
        self.config = self.home / 'config.toml'
        self.config.write_text('model = "existing-model"\n', encoding='utf-8')
        self.agent = self.home / 'agents' / 'design_engineer.toml'
        self.agent.parent.mkdir()
        self.agent.write_text('custom agent unchanged', encoding='utf-8')
        self.other = self.home / 'plugins' / 'unrelated-plugin-source' / 'data.bin'
        self.other.parent.mkdir(parents=True)
        self.other.write_bytes(b'existing plugin and data')

    def fake_cli(self, command, **kwargs):
        self.assertEqual(kwargs['env']['CODEX_HOME'], str(self.home))
        return subprocess.CompletedProcess(command, 0, '{}', '')

    def test_plan_runs_without_other_plugins_and_without_writing(self):
        isolated = Path(self.temporary.name) / 'absent home'
        result = subprocess.run([sys.executable, '-B', str(ROOT / 'install.py'), '--plan', '--codex-home', str(isolated)], capture_output=True, text=True, encoding='utf-8')
        self.assertEqual(result.returncode, 0, result.stderr)
        details = json.loads(result.stdout)
        self.assertEqual(details['plugin'], 'video-story-studio@video-story-studio-personal')
        self.assertFalse(isolated.exists())

    def test_install_is_independent_idempotent_and_preserves_unrelated_state(self):
        with patch.object(installer.subprocess, 'run', side_effect=self.fake_cli) as cli:
            first = installer.install_package(ROOT, self.home, 'fake-codex')
            target = Path(first['personal_source'])
            unknown = target / 'user-note.txt'
            unknown.write_text('keep me', encoding='utf-8')
            second = installer.install_package(ROOT, self.home, 'fake-codex')
        self.assertEqual(second['files_changed'], [])
        self.assertEqual(cli.call_count, 4)
        commands = [call.args[0] for call in cli.call_args_list]
        self.assertEqual(commands[0], ['fake-codex', 'plugin', 'marketplace', 'add', str(target), '--json'])
        self.assertEqual(commands[1], ['fake-codex', 'plugin', 'add', 'video-story-studio@video-story-studio-personal', '--json'])
        self.assertEqual(self.config.read_text(encoding='utf-8'), 'model = "existing-model"\n')
        self.assertEqual(self.agent.read_text(encoding='utf-8'), 'custom agent unchanged')
        self.assertEqual(self.other.read_bytes(), b'existing plugin and data')
        self.assertEqual(unknown.read_text(encoding='utf-8'), 'keep me')
        self.assertFalse((target / 'agents').exists())
        self.assertTrue((target / 'plugin/skills/video-story-studio/SKILL.md').is_file())

    def test_foreign_source_is_rejected_before_any_cli_or_overwrite(self):
        target = self.home / 'plugins/video-story-studio-source'
        target.mkdir(parents=True)
        protected = target / 'keep.txt'
        protected.write_text('foreign content', encoding='utf-8')
        with patch.object(installer.subprocess, 'run') as cli:
            with self.assertRaises(ValueError):
                installer.install_package(ROOT, self.home, 'fake-codex')
        cli.assert_not_called()
        self.assertEqual(protected.read_text(encoding='utf-8'), 'foreign content')
        self.assertEqual(list(target.iterdir()), [protected])

    def test_cli_failure_preserves_original_config_backup(self):
        before = self.config.read_bytes()
        def fail(command, **kwargs):
            self.config.write_text('partial CLI change', encoding='utf-8')
            return subprocess.CompletedProcess(command, 1, '', 'simulated failure')
        with patch.object(installer.subprocess, 'run', side_effect=fail):
            with self.assertRaisesRegex(ValueError, 'simulated failure'):
                installer.install_package(ROOT, self.home, 'fake-codex')
        backups = list((self.home / 'video-story-studio-backups').glob('*/config.toml'))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_bytes(), before)

    def test_uninstall_only_unregisters_video_story_studio_and_preserves_files(self):
        with patch.object(installer.subprocess, 'run', side_effect=self.fake_cli):
            installed = installer.install_package(ROOT, self.home, 'fake-codex')
        target = Path(installed['personal_source'])
        with patch.object(installer.subprocess, 'run', side_effect=self.fake_cli) as cli:
            result = installer.uninstall_package(self.home, 'fake-codex')
        self.assertTrue(result['uninstalled'])
        self.assertEqual([call.args[0] for call in cli.call_args_list], [
            ['fake-codex', 'plugin', 'remove', 'video-story-studio@video-story-studio-personal', '--json'],
            ['fake-codex', 'plugin', 'marketplace', 'remove', 'video-story-studio-personal', '--json'],
        ])
        self.assertTrue(target.is_dir())
        self.assertEqual(self.agent.read_text(encoding='utf-8'), 'custom agent unchanged')
        self.assertEqual(self.other.read_bytes(), b'existing plugin and data')


if __name__ == '__main__':
    unittest.main()
