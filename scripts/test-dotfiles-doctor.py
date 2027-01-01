#!/usr/bin/env python3
"""Synthetic homes and executables; never inspect the operator's settings."""
from contextlib import redirect_stdout
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
loader = importlib.machinery.SourceFileLoader('doctor', str(ROOT / 'bin/dotfiles-doctor'))
spec = importlib.util.spec_from_loader(loader.name, loader)
doctor = importlib.util.module_from_spec(spec)
loader.exec_module(doctor)


class DoctorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / 'home'
        self.repo = self.root / 'repo'
        self.fakebin = self.root / 'bin'
        self.fakebin.mkdir()
        (self.repo / 'scripts').mkdir(parents=True)
        (self.home / '.local/bin').mkdir(parents=True)
        (self.repo / 'scripts/install-targets.sh').write_text((ROOT / 'scripts/install-targets.sh').read_text())
        inventory = subprocess.check_output(['/bin/bash', '-c',
            'source "$1/scripts/install-targets.sh"; install_targets "$1"', 'test', str(self.repo)], text=True)
        self.rows = [line.split('|') for line in inventory.splitlines()]
        for kind, source, target, mode in self.rows:
            source, target = self.repo / source, self.home / target
            source.parent.mkdir(parents=True, exist_ok=True)
            target.parent.mkdir(parents=True, exist_ok=True)
            if kind == 'file':
                source.write_text('fixture\n')
                source.chmod(int(mode, 8))
            else:
                source.mkdir(exist_ok=True)
            target.symlink_to(source)
        self.env = patch.dict(os.environ, {'PATH': str(self.home / '.local/bin') + os.pathsep + str(self.fakebin) + os.pathsep + os.defpath})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.check = doctor.Doctor(self.repo, self.home)
        # macOS may scan newly created executable fixtures on first launch.
        # Test the hard time bound separately with a short explicit deadline.
        timeout_patch = patch.object(doctor, 'TIMEOUT', 10)
        timeout_patch.start()
        self.addCleanup(timeout_patch.stop)

    def binary(self, name, body="printf 'tool 22.0\\n'"):
        path = self.fakebin / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)
        return path

    def output(self, method, *args):
        stream = io.StringIO()
        with redirect_stdout(stream):
            method(*args)
        return stream.getvalue()

    def git(self, cwd, *args):
        # Drop inherited GIT_* so a hook-launched run can never touch a real repository.
        env = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
        env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1')
        subprocess.run(['git', '-C', str(cwd), '-c', 'user.name=fixture', '-c', 'user.email=fixture@example.invalid', *args],
                       check=True, capture_output=True, env=env, timeout=30)

    def worktree(self):
        """Commit the installed fixture checkout and return a real worktree of it."""
        self.git(self.repo, 'init', '-q')
        self.git(self.repo, 'add', '-A')
        self.git(self.repo, 'commit', '-qm', 'fixture')
        path = self.root / 'worktree'
        self.git(self.repo, 'worktree', 'add', '-q', '-b', 'fixture-branch', str(path))
        return path

    def relink(self, target, source):
        path = self.home / target
        path.unlink()
        path.symlink_to(source)

    def claude_settings(self, data):
        # Replace fixture link so test writes never follow it to source.
        path = self.home / '.claude/settings.json'
        path.write_text(json.dumps(data))

    def full_hooks(self):
        events = ('UserPromptSubmit', 'PostToolBatch', 'Stop', 'StopFailure', 'SubagentStart',
                  'SubagentStop', 'SessionStart', 'SessionEnd', 'Notification', 'PermissionRequest', 'Interrupt')
        return {'hooks': {event: [{**({'matcher': 'permission_prompt|elicitation_dialog|elicitation_url_dialog'} if event == 'Notification' else {}),
                                  'hooks': [{'type': 'command', 'command': '$HOME/.claude/hooks/tmux-agent-depth.sh'}]}]
                          for event in events},
                'statusLine': {'type': 'command', 'command': '~/.claude/statusline.sh'}}

    def test_targets_healthy_links_and_copies(self):
        self.assertNotIn('FAIL', self.output(self.check.targets))
        target = self.home / '.tmux.conf'
        target.unlink()
        target.write_text('customized copy accepted\n')
        self.assertNotIn('FAIL', self.output(self.check.targets))

    def test_absent_stale_wrong_and_nonexecutable_targets(self):
        target = self.home / '.tmux.conf'
        target.unlink()
        self.assertIn('missing or wrong type', self.output(self.check.targets))
        target.symlink_to(self.root / 'absent')
        self.assertIn('stale link', self.output(self.check.targets))
        target.unlink()
        other = self.root / 'other'
        other.write_text('unrelated')
        target.symlink_to(other)
        self.assertIn('wrong link', self.output(self.check.targets))
        (self.repo / 'bin/dotfiles-doctor').chmod(0o644)
        self.assertIn('not executable', self.output(self.check.targets))
        self.assertEqual(other.read_text(), 'unrelated')

    def test_worktree_warns_about_links_into_the_main_checkout(self):
        check = doctor.Doctor(self.worktree(), self.home)
        lines = self.output(check.targets).splitlines()
        self.assertEqual(len(lines), len(self.rows))
        for line in lines:
            self.assertRegex(line, r'^WARN .*links to the main checkout')
            self.assertNotIn('rerun installer', line)
        self.assertFalse(check.failed)
        (self.repo / 'bin/dotfiles-doctor').chmod(0o644)
        self.assertIn('FAIL .local/bin/dotfiles-doctor: not executable', self.output(check.targets))

    def test_worktree_still_fails_unverified_links(self):
        worktree = self.worktree()
        clone = self.root / 'clone'
        self.git(self.root, 'clone', '-q', str(self.repo), str(clone))
        # A .git file naming the real repository is forgeable, so it proves nothing.
        forged = self.root / 'forged'
        (forged / 'tmux').mkdir(parents=True)
        (forged / 'tmux/tmux.conf').write_text('unrelated')
        (forged / '.git').write_text(f'gitdir: {self.repo}/.git\n')
        # A second worktree is as temporary as this one.
        sibling = self.root / 'sibling'
        self.git(self.repo, 'worktree', 'add', '-q', '--detach', str(sibling))
        for source, message in ((clone / 'tmux/tmux.conf', 'wrong link'),
                                (forged / 'tmux/tmux.conf', 'wrong link'),
                                (sibling / 'tmux/tmux.conf', 'wrong link'),
                                (self.repo / 'codex/AGENTS.md', 'wrong link'),
                                (self.repo / 'tmux/absent', 'stale link')):
            with self.subTest(source=source.relative_to(self.root)):
                self.relink('.tmux.conf', source)
                check = doctor.Doctor(worktree, self.home)
                line = next(line for line in self.output(check.targets).splitlines() if ' .tmux.conf:' in line)
                self.assertTrue(line.startswith(f'FAIL .tmux.conf: {message}'), line)
                self.assertIn('not a worktree', line)
                self.assertTrue(check.failed)

    def test_main_checkout_fails_live_links_into_a_worktree(self):
        worktree = self.worktree()
        self.relink('.tmux.conf', worktree / 'tmux/tmux.conf')
        self.relink('.codex/config.toml', worktree / 'codex/config.toml')
        output = self.output(self.check.targets)
        for target in ('.tmux.conf', '.codex/config.toml'):
            self.assertIn(f'FAIL {target}: wrong link; rerun installer --link from the main checkout', output)
        self.assertNotIn('WARN', output)
        with patch.object(doctor, 'settings', side_effect=AssertionError('unsafe settings read')):
            self.assertIn('unsafe link', self.output(self.check.read_settings, '.codex/config.toml', doctor.tomllib.loads))

    def test_links_elsewhere_fail_without_git_proof(self):
        worktree = self.worktree()
        probe = doctor.probe

        def no_git(argv):
            if argv[0] == 'git':
                raise FileNotFoundError('git')
            return probe(argv)

        with patch.object(doctor, 'probe', side_effect=no_git):
            self.assertIn('FAIL .tmux.conf: wrong link', self.output(doctor.Doctor(worktree, self.home).targets))
        # An unpacked copy inside some other repository is not one of its checkouts.
        (worktree / '.git').unlink()
        self.git(self.root, 'init', '-q')
        (self.root / 'tmux').mkdir()
        (self.root / 'tmux/tmux.conf').write_text('unrelated')
        self.relink('.tmux.conf', self.root / 'tmux/tmux.conf')
        output = self.output(doctor.Doctor(worktree, self.home).targets)
        self.assertIn('FAIL .tmux.conf: wrong link', output)
        self.assertNotIn('WARN', output)

    def test_exit_code_from_worktree(self):
        for name in ('cc', 'curl', 'tmux', 'nvim', 'tree-sitter', 'rg', 'jq', 'wezterm', 'code'):
            (self.fakebin / name).symlink_to('/bin/echo')
        # In process, so the fixture TIMEOUT applies and a loaded machine cannot fail a probe.
        argv = ['dotfiles-doctor', '--repo', str(self.worktree()), '--home', str(self.home)]
        codes = []
        with patch.object(sys, 'argv', argv):
            output = self.output(lambda: codes.append(doctor.main()))
            self.assertEqual(codes, [0], output)
            self.assertIn('WARN .tmux.conf', output)
            self.relink('.tmux.conf', self.root / 'absent')
            output = self.output(lambda: codes.append(doctor.main()))
        self.assertEqual(codes, [0, 1], output)

    def test_tools_missing_old_supported_and_private_output(self):
        with patch('shutil.which', return_value=None):
            self.assertIn('missing on PATH', self.output(self.check.tool, 'node'))
        self.binary('node', "printf 'v20.0.0\\n'")
        self.assertIn('requires version 22+', self.output(self.check.tool, 'node', ('--version',), 22))
        self.binary('node', "printf 'v22.1.0 SECRET_TOKEN\\n'")
        output = self.output(self.check.tool, 'node', ('--version',), 22)
        self.assertIn('OK node', output)
        self.assertNotIn('SECRET_TOKEN', output)

    def test_agent_binaries_never_execute(self):
        marker = self.root / 'executed'
        self.binary('claude', f'touch "{marker}"; exit 1')
        self.claude_settings(self.full_hooks())
        self.assertNotIn('FAIL', self.output(self.check.claude))
        self.assertFalse(marker.exists())

    def test_partial_hook_and_wrong_matcher(self):
        self.binary('claude')
        config = self.full_hooks()
        del config['hooks']['StopFailure']
        config['hooks']['Notification'][0]['matcher'] = 'permission_prompt'
        self.claude_settings(config)
        output = self.output(self.check.claude)
        self.assertIn('FAIL StopFailure', output)
        self.assertIn('FAIL Notification', output)
        self.assertIn('OK UserPromptSubmit', output)

    def test_a_registration_without_the_newer_events_only_warns(self):
        self.binary('claude')
        config = self.full_hooks()
        self.claude_settings(config)
        self.assertIn('OK Interrupt', self.output(self.check.claude))
        self.assertIn('OK PermissionRequest', self.output(self.check.claude))
        del config['hooks']['Interrupt']
        del config['hooks']['PermissionRequest']
        config['hooks']['Notification'][0]['matcher'] = 'permission_prompt|elicitation_dialog'
        self.claude_settings(config)
        output = self.output(self.check.claude)
        self.assertNotIn('FAIL', output)
        self.assertIn('WARN Interrupt', output)
        self.assertIn('WARN PermissionRequest', output)
        self.assertIn('WARN Notification', output)

    def test_recipe_and_installer_list_the_doctors_events(self):
        recipe = (ROOT / 'docs/agent-status.md').read_text().split('### Registering the hooks')[1]
        hooks = json.loads(recipe.split('```json')[1].split('```')[0])['hooks']
        self.assertEqual(set(hooks), set(doctor.CLAUDE_EVENTS))
        self.assertEqual(hooks['Notification'][0]['matcher'], doctor.NOTIFICATION_MATCHER)
        notice = (ROOT / 'install-macos.sh').read_text()
        listed = re.findall(r"^  printf '  (\w+) +-> ~/.claude/hooks/tmux-agent-depth.sh", notice, re.M)
        self.assertEqual(sorted(listed), sorted(doctor.CLAUDE_EVENTS))
        self.assertIn('matcher: ' + doctor.NOTIFICATION_MATCHER, notice)

    def test_malformed_settings_do_not_leak_and_are_bounded(self):
        self.binary('claude')
        path = self.home / '.claude/settings.json'
        for text in ('SECRET_TOKEN: malformed', '{"hooks": "SECRET_TOKEN"}',
                     '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":{"SECRET_TOKEN":1}}]}]}}',
                     'SECRET_TOKEN' * doctor.LIMIT):
            path.write_text(text)
            output = self.output(self.check.claude)
            self.assertIn('FAIL', output)
            self.assertNotIn('SECRET_TOKEN', output)
        path.unlink()
        os.mkfifo(path)
        start = time.monotonic()
        self.assertIn('FAIL', self.output(self.check.claude))
        self.assertLess(time.monotonic() - start, 1)

    def test_codex_toml_is_not_executed_or_disclosed(self):
        marker = self.root / 'executed'
        self.binary('codex', f'touch "{marker}"')
        self.binary('node')
        config = self.home / '.codex/config.toml'
        config.unlink()
        config.write_text('secret = "SECRET_TOKEN"\n[[hooks.SessionStart]]\n[[hooks.SessionStart.hooks]]\n'
                          'type = "command"\ncommand = \'"$HOME/.local/bin/codex-restore" capture-hook\'\n')
        output = self.output(self.check.codex)
        self.assertNotIn('FAIL', output)
        self.assertNotIn('SECRET_TOKEN', output)
        self.assertIn('manually review /hooks trust', output)
        self.assertFalse(marker.exists())
        config.write_text('secret = "SECRET_TOKEN"\n[broken')
        output = self.output(self.check.codex)
        self.assertIn('FAIL', output)
        self.assertNotIn('SECRET_TOKEN', output)

    def test_settings_links_cannot_redirect_to_private_files(self):
        private = self.root / 'private'
        private.write_text('{"secret":"SECRET_TOKEN"}')
        path = self.home / '.claude/settings.json'
        path.symlink_to(private)
        with patch.object(doctor, 'settings', side_effect=AssertionError('unsafe settings read')):
            self.assertIn('unsafe link', self.output(self.check.read_settings, '.claude/settings.json', json.loads))
            config = self.home / '.codex/config.toml'
            config.unlink()
            config.symlink_to(private)
            self.assertIn('unsafe link', self.output(self.check.read_settings, '.codex/config.toml', doctor.tomllib.loads))
        # Preserve the installer's legitimate --link mode for managed Codex config.
        config.unlink()
        config.symlink_to(self.repo / 'codex/config.toml')
        (self.repo / 'codex/config.toml').write_text('model = "fixture"')
        self.assertEqual(self.check.read_settings('.codex/config.toml', doctor.tomllib.loads), {'model': 'fixture'})
        # The low-level open also rejects a link that appears after validation.
        with self.assertRaises(OSError):
            doctor.settings(path, json.loads)

    def test_worktree_reads_only_the_verified_installed_codex_config(self):
        source = self.repo / 'codex/config.toml'
        source.write_text('model = "installed"')
        worktree = self.worktree()
        (worktree / 'codex/config.toml').write_text('model = "worktree"')
        clone = self.root / 'clone'
        self.git(self.root, 'clone', '-q', str(self.repo), str(clone))
        check = doctor.Doctor(worktree, self.home)
        read = (check.read_settings, '.codex/config.toml', doctor.tomllib.loads)
        self.assertEqual(self.output(*read), '')
        self.assertEqual(check.read_settings(*read[1:]), {'model': 'installed'})
        private = self.root / 'private'
        private.write_text('secret = "SECRET_TOKEN"')
        with patch.object(doctor, 'settings', side_effect=AssertionError('unsafe settings read')):
            for unsafe in (clone / 'codex/config.toml', self.repo / 'codex/AGENTS.md', private):
                self.relink('.codex/config.toml', unsafe)
                self.assertIn('unsafe link', self.output(*read))
            # Only the Codex config may be a link, even to the verified file.
            (self.home / '.claude/settings.json').symlink_to(source)
            self.assertIn('unsafe link', self.output(check.read_settings, '.claude/settings.json', json.loads))
            # A verified checkout must not forward the read through a link of its own.
            source.unlink()
            source.symlink_to(private)
            self.relink('.codex/config.toml', source)
            self.assertIn('unsafe link', self.output(*read))

    def test_probe_accepts_a_process_group_that_already_exited(self):
        # macOS answers EPERM, not ESRCH, when only zombies remain in the group.
        with patch.object(doctor.os, 'killpg', side_effect=PermissionError):
            self.assertEqual(doctor.probe(['/bin/echo', 'done']), 'done\n')

    def test_probe_time_and_output_limits(self):
        sleeper = self.binary('sleeper', 'sleep 10')
        start = time.monotonic()
        with patch.object(doctor, 'TIMEOUT', 0.15), self.assertRaises(ValueError):
            doctor.probe([str(sleeper)])
        self.assertLess(time.monotonic() - start, 2)
        flood = self.binary('flood', 'while :; do printf "SECRET_TOKEN%.0s" 1 2 3 4 5 6 7 8 9; done')
        with self.assertRaisesRegex(ValueError, 'output exceeded limit'):
            doctor.probe([str(flood)])

    def test_cli_healthy_optional_disabled_and_exit_codes(self):
        for name in ('git', 'cc', 'curl', 'tmux', 'nvim', 'tree-sitter', 'rg', 'jq', 'wezterm', 'code'):
            (self.fakebin / name).symlink_to('/bin/echo')
        # Default checks must not parse private settings, even malformed data.
        config = self.home / '.codex/config.toml'
        config.unlink()
        config.write_text('SECRET_TOKEN: invalid TOML')
        (self.home / '.claude/settings.json').write_text('SECRET_TOKEN: invalid JSON')
        command = [sys.executable, str(ROOT / 'bin/dotfiles-doctor'), '--repo', str(self.repo), '--home', str(self.home)]
        result = subprocess.run(command, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('OFF codex', result.stdout)
        self.assertNotIn('FAIL', result.stdout)
        self.assertNotIn('SECRET_TOKEN', result.stdout)
        with patch.object(sys, 'argv', command[1:]), patch.object(doctor, 'settings', side_effect=AssertionError('unselected settings read')):
            self.assertNotIn('FAIL', self.output(doctor.main))
        (self.home / '.tmux.conf').unlink()
        result = subprocess.run(command, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 1)
        result = subprocess.run(command + ['--integration', 'unsupported'], capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 2)


if __name__ == '__main__':
    unittest.main()
