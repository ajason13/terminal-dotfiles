#!/usr/bin/env python3
"""Synthetic store/lifecycle tests; never inspect the operator's tmux or state."""
import contextlib
import copy
import fcntl
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import types
import sys
sys.dont_write_bytecode = True
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
loader = importlib.machinery.SourceFileLoader('observation', str(ROOT / 'bin/tmux-agent-observation'))
spec = importlib.util.spec_from_loader(loader.name, loader)
obs = importlib.util.module_from_spec(spec)
loader.exec_module(obs)


class Tmux:
    def __init__(self, identity):
        self.identity = identity

    def panes(self):
        return {self.identity['id']: copy.deepcopy(self.identity)}

    def token(self, pane, value):
        assert pane == self.identity['id']
        self.identity['token'] = value


class Observations(unittest.TestCase):
    def setUp(self):
        # realpath resolves macOS's /var -> /private/var before testing safe walks.
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.store = str(self.root / 'store')
        self.gen = obs.generation(obs.process(os.getpid()))
        self.identity = dict(server=self.gen, pane=self.gen, id='%0', token='', epoch='123')
        self.tmux = Tmux(self.identity)
        self.now = time.time_ns()
        self.env = patch.dict(os.environ, TMUX_PANE='%0', TMUX=f'/synthetic,{os.getpid()},0')
        self.env.start()
        self.producer = patch.object(obs, 'producer', return_value=self.gen)
        self.producer.start()
        self.fire('SessionStart')

    def tearDown(self):
        self.producer.stop()
        self.env.stop()
        self.temp.cleanup()

    def fire(self, event, session='session', agent='', notification='', at=None, prompt='p1'):
        self.now += 1000000
        obs.observe(self.tmux, self.store, event, session, agent, notification,
                    now=self.now if at is None else at, prompt=prompt)

    def read(self, now=None):
        return obs.read(self.tmux, self.store, ['%0'], now=self.now if now is None else now)['%0']

    def start_other_session(self):
        # Only a SessionStart in another pane runs the store's retention pass.
        self.now += 1000000
        other = Tmux({**self.identity, 'id': '%1', 'token': ''})
        with patch.dict(os.environ, TMUX_PANE='%1'):
            obs.observe(other, self.store, 'SessionStart', 'other', now=self.now)

    def path(self, suffix='.json'):
        return Path(self.store) / (obs.record_key(self.identity) + suffix)

    def test_presence_does_not_establish_active(self):
        self.assertEqual(self.read()['state'], 'unknown')
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'unknown')

    def test_wait_precedence_and_own_clear(self):
        self.fire('UserPromptSubmit')
        self.fire('SubagentStart', agent='a')
        self.fire('SubagentStart', agent='b')
        self.fire('Notification', agent='a', notification='elicitation_dialog')
        self.assertEqual(self.read()['state'], 'question')
        self.fire('Notification', agent='b', notification='permission_prompt')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('SubagentStop', agent='b')
        self.assertEqual(self.read()['state'], 'question')
        self.fire('PostToolBatch', agent='a')
        self.assertEqual(self.read()['state'], 'active')
        self.assertEqual(self.read()['agents'], 1)

    def test_active_expires_exactly_and_a_wait_does_not(self):
        self.fire('UserPromptSubmit')
        self.fire('SubagentStart', agent='a')
        self.assertEqual(self.read(now=self.now + obs.TTL_NS - 1)['agents'], 1)
        self.assertEqual(self.read(now=self.now + obs.TTL_NS)['state'], 'unknown')
        self.fire('Notification', agent='a', notification='permission_prompt')
        waiting = self.read(now=self.now + 10 * obs.TTL_NS)
        self.assertEqual((waiting['state'], waiting['at'], waiting['agents']), ('permission', self.now, 0))

    def test_every_kind_of_wait_outlives_the_ttl(self):
        for event, notification, state in (('Notification', 'permission_prompt', 'permission'),
                                           ('Notification', 'elicitation_dialog', 'question'),
                                           ('Stop', 'closing_question', 'question')):
            with self.subTest(notification):
                self.fire('UserPromptSubmit')
                self.fire(event, notification=notification)
                self.assertEqual(self.read(now=self.now + obs.TTL_NS)['state'], state)

    def test_only_its_own_agent_or_a_prompt_clears_an_old_wait(self):
        self.fire('UserPromptSubmit')
        self.fire('SubagentStart', agent='a')
        self.fire('Notification', notification='permission_prompt')
        self.now += obs.TTL_NS
        self.fire('PostToolBatch', agent='a')
        self.fire('SubagentStop', agent='a')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'unknown')
        self.fire('Notification', notification='permission_prompt')
        self.now += obs.TTL_NS
        self.fire('UserPromptSubmit')
        self.assertEqual(self.read()['state'], 'active')

    def test_another_session_start_keeps_a_live_panes_record(self):
        self.fire('UserPromptSubmit')
        self.fire('Notification', notification='permission_prompt')
        self.now += obs.TTL_NS
        self.start_other_session()
        self.assertEqual(self.read()['state'], 'permission')

    def test_an_idle_live_pane_can_still_report_a_wait_after_retention(self):
        self.fire('UserPromptSubmit')
        self.fire('Stop')
        self.now += obs.TTL_NS
        self.start_other_session()
        self.fire('UserPromptSubmit')
        self.fire('Notification', notification='permission_prompt')
        self.assertEqual(self.read()['state'], 'permission')

    def test_an_old_wait_ends_with_its_process(self):
        agent = subprocess.Popen(['sleep', '60'])
        try:
            with patch.object(obs, 'producer', return_value=obs.generation(obs.process(agent.pid))):
                self.fire('SessionStart')
                self.fire('Notification', notification='permission_prompt')
            self.now += obs.TTL_NS
            self.assertEqual(self.read()['state'], 'permission')
        finally:
            agent.kill()
            agent.wait()
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})
        self.start_other_session()
        self.assertFalse(self.path().exists())

    def test_retention_reclaims_a_closed_session_of_a_live_process(self):
        self.fire('SessionEnd')
        self.now += obs.TTL_NS
        self.start_other_session()
        self.assertFalse(self.path().exists())

    def test_heartbeat_cannot_reopen_expired_turn(self):
        self.fire('UserPromptSubmit')
        self.now += obs.TTL_NS
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'unknown')

    def test_stop_is_ended_not_success_and_subagent_cannot_end_lead(self):
        self.fire('UserPromptSubmit')
        self.fire('Stop', agent='other')
        self.assertEqual(self.read()['state'], 'active')
        self.fire('StopFailure')
        self.assertEqual(self.read()['state'], 'ended')
        self.assertNotIn('success', json.dumps(self.read()))
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'ended')
        self.assertEqual(self.read(now=self.now + obs.TTL_NS)['state'], 'unknown')

    def test_interrupt_ends_the_lead_turn_and_its_wait(self):
        self.fire('UserPromptSubmit')
        self.fire('Interrupt')
        self.assertEqual(self.read()['state'], 'ended')
        for notification in ('permission_prompt', 'elicitation_dialog', 'elicitation_url_dialog'):
            with self.subTest(notification):
                self.fire('UserPromptSubmit')
                self.fire('Notification', notification=notification)
                self.assertIn(self.read()['state'], {'permission', 'question'})
                self.fire('Interrupt')
                self.assertEqual(self.read()['state'], 'ended')
        self.assertEqual(self.read(now=self.now + obs.TTL_NS)['state'], 'unknown')

    def test_interrupt_keeps_background_subagents(self):
        self.fire('UserPromptSubmit')
        self.fire('SubagentStart', agent='a')
        self.fire('Interrupt')
        self.assertEqual((self.read()['state'], self.read()['agents']), ('active', 1))
        self.fire('SubagentStop', agent='a')
        self.assertEqual(self.read()['state'], 'ended')

    def test_a_subagent_interrupt_cannot_clear_the_lead(self):
        self.fire('UserPromptSubmit')
        self.fire('Interrupt', agent='a')
        self.assertEqual(self.read()['state'], 'active')
        self.fire('Notification', notification='permission_prompt')
        self.fire('Interrupt', agent='a')
        self.assertEqual(self.read()['state'], 'permission')

    def ask(self, *agents):
        # The order Claude Code 2.1.358 sends: a request that names its agent, then
        # seconds later a notification that does not.
        for agent in agents:
            self.fire('PermissionRequest', agent=agent)
        self.fire('Notification', notification='permission_prompt')

    def test_a_request_alone_shows_nothing(self):
        self.fire('UserPromptSubmit')
        self.fire('PermissionRequest', agent='a')
        self.assertEqual((self.read()['state'], self.read()['agents']), ('active', 0))
        # A rule or another hook allowed it, so no notification came. Nothing stays behind.
        self.fire('PostToolBatch', agent='a')
        self.ask('')
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'active')

    def test_a_subagents_prompt_ends_with_its_own_batch_or_stop(self):
        for ending in ('PostToolBatch', 'SubagentStop'):
            with self.subTest(ending):
                self.fire('UserPromptSubmit')
                self.fire('SubagentStart', agent='a')
                self.fire('SubagentStart', agent='b')
                self.ask('a')
                self.fire('PostToolBatch')
                self.fire(ending, agent='b')
                self.assertEqual(self.read()['state'], 'permission')
                self.fire(ending, agent='a')
                self.assertEqual(self.read()['state'], 'active')

    def test_queued_prompts_each_wait_for_their_own_agent(self):
        for first, last in (('a', 'b'), ('b', 'a')):
            self.fire('UserPromptSubmit')
            self.ask('a', 'b')
            self.fire('PostToolBatch', agent=first)
            self.assertEqual(self.read()['state'], 'permission')
            self.fire('PostToolBatch', agent=last)
            self.assertEqual(self.read()['state'], 'active')
        self.ask('a', 'b')
        self.fire('PostToolBatch', agent='a')
        # The queued prompt reaches the screen, so Claude notifies a second time.
        self.fire('Notification', notification='permission_prompt')
        self.fire('PostToolBatch', agent='b')
        self.assertEqual(self.read()['state'], 'active')

    def test_a_request_behind_an_open_prompt_waits_at_once(self):
        self.fire('UserPromptSubmit')
        self.ask('a')
        self.fire('PermissionRequest', agent='b')
        self.fire('PostToolBatch', agent='a')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('PostToolBatch', agent='b')
        self.assertEqual(self.read()['state'], 'active')

    def test_a_lead_request_survives_a_subagents_batch(self):
        self.fire('UserPromptSubmit')
        self.fire('SubagentStart', agent='a')
        self.ask('')
        self.fire('PostToolBatch', agent='a')
        self.fire('SubagentStop', agent='a')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('PostToolBatch')
        self.assertEqual(self.read()['state'], 'active')

    def test_an_interrupt_ends_the_leads_prompt_but_not_a_subagents(self):
        self.fire('UserPromptSubmit')
        self.ask('', 'a')
        self.fire('Interrupt')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('PostToolBatch', agent='a')
        self.assertEqual(self.read()['state'], 'ended')

    def test_a_finished_subagent_does_not_clear_anothers_prompt(self):
        # Its result starts a lead turn, which looks like a prompt that you typed.
        self.fire('UserPromptSubmit')
        self.ask('a')
        self.fire('UserPromptSubmit', notification='task_notification')
        self.assertEqual(self.read()['state'], 'permission')
        self.fire('PostToolBatch', agent='a')
        self.assertEqual(self.read()['state'], 'active')
        self.ask('a')
        self.fire('UserPromptSubmit')
        self.assertEqual(self.read()['state'], 'active')

    def test_a_queued_turn_reopens_after_an_interrupt(self):
        # A queued message runs after Esc without a new UserPromptSubmit.
        self.fire('UserPromptSubmit')
        self.fire('Interrupt')
        self.fire('PostToolBatch', agent='a', prompt='p2')
        self.assertEqual(self.read()['state'], 'ended')
        self.fire('PostToolBatch', prompt='p2')
        self.assertEqual(self.read()['state'], 'active')
        self.fire('Stop', prompt='p2')
        self.fire('PostToolBatch', prompt='p2')
        self.assertEqual(self.read()['state'], 'ended')

    def test_a_late_batch_of_the_interrupted_turn_cannot_reopen_it(self):
        for prompt in ('p1', ''):
            with self.subTest(prompt):
                self.fire('UserPromptSubmit', prompt=prompt)
                self.fire('Interrupt', prompt=prompt)
                self.fire('PostToolBatch', prompt=prompt)
                self.assertEqual(self.read()['state'], 'ended')
        self.fire('UserPromptSubmit')
        self.fire('Interrupt')
        self.fire('PostToolBatch', prompt='')
        self.assertEqual(self.read()['state'], 'ended')
        self.fire('Interrupt', prompt='')
        self.fire('PostToolBatch', prompt='p2')
        self.assertEqual(self.read()['state'], 'ended')

    def test_only_a_fresh_interrupt_reopens_never_a_stop_or_expiry(self):
        for ending in ('Stop', 'StopFailure'):
            with self.subTest(ending):
                self.fire('UserPromptSubmit')
                self.fire('Interrupt')
                self.fire(ending)
                self.fire('PostToolBatch', prompt='p2')
                self.assertEqual(self.read()['state'], 'ended')
        self.fire('UserPromptSubmit')
        self.fire('Interrupt')
        self.now += obs.TTL_NS
        self.fire('PostToolBatch', prompt='p2')
        self.assertEqual(self.read()['state'], 'unknown')

    def test_the_store_never_holds_a_raw_prompt_id(self):
        self.fire('UserPromptSubmit', prompt='raw-prompt-id')
        self.fire('Interrupt', prompt='raw-prompt-id')
        self.assertNotIn('raw-prompt-id', self.path().read_text())

    def test_only_a_lead_stop_records_a_closing_question(self):
        self.fire('UserPromptSubmit')
        self.fire('SubagentStart', agent='a')
        self.fire('Stop', agent='a', notification='closing_question')
        self.assertEqual(self.read()['state'], 'active')
        self.fire('Notification', notification='closing_question')
        self.assertEqual(self.read()['state'], 'active')
        self.fire('SubagentStop', agent='a')
        self.fire('StopFailure', notification='closing_question')
        self.assertEqual(self.read()['state'], 'ended')
        self.fire('Stop', notification='closing_question')
        self.assertEqual(self.read()['state'], 'question')
        self.fire('Stop')
        self.assertEqual(self.read()['state'], 'ended')

    def test_end_invalidates_and_old_session_cannot_update_new(self):
        self.fire('UserPromptSubmit')
        self.fire('SessionEnd')
        self.fire('UserPromptSubmit')
        self.assertEqual(self.read()['state'], 'unknown')
        self.fire('SessionStart', session='new')
        self.fire('UserPromptSubmit', session='new')
        self.fire('Stop', session='session')
        self.assertEqual(self.read()['state'], 'active')

    def test_subagent_sessionstart_does_not_clear_lead(self):
        self.fire('UserPromptSubmit')
        self.fire('SessionStart', agent='child')
        self.assertEqual(self.read()['state'], 'active')

    def test_out_of_order_and_future_clock_rejected(self):
        self.fire('UserPromptSubmit')
        old = self.now
        self.fire('Stop')
        self.fire('UserPromptSubmit', at=old)
        self.assertEqual(self.read()['state'], 'ended')
        self.assertEqual(self.read(now=old)['state'], 'unknown')

    def test_identity_reuse_and_server_change(self):
        self.fire('UserPromptSubmit')
        for key in ('pane', 'server'):
            original = self.identity[key]
            self.identity[key] = {**original, 'start': '1:1'}
            self.assertEqual(self.read()['state'], 'unknown')
            self.identity[key] = original
        old = self.identity['token']
        self.identity['token'] = '0' * 32
        self.assertEqual(self.read()['state'], 'unknown')
        self.identity['token'] = old
        with patch.object(obs, 'alive', return_value=False):
            self.assertEqual(self.read()['state'], 'unknown')

    def test_read_rechecks_identity_and_server_snapshot(self):
        self.fire('UserPromptSubmit')
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now, server_start='wrong'), {})
        calls = 0
        original = self.tmux.panes
        def changing():
            nonlocal calls
            calls += 1
            value = original()
            if calls == 2:
                value['%0']['token'] = '0' * 32
            return value
        with patch.object(self.tmux, 'panes', changing):
            self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})

    def test_reject_wrong_producer_and_inherited_server(self):
        self.fire('UserPromptSubmit')
        before = self.path().read_bytes()
        with patch.object(obs, 'producer', side_effect=ValueError):
            with self.assertRaises(ValueError):
                self.fire('Stop')
        with patch.dict(os.environ, TMUX='/synthetic,1,0'):
            self.fire('Stop')
        self.assertEqual(self.path().read_bytes(), before)

    def test_symlink_and_permissions_fail_closed(self):
        self.fire('UserPromptSubmit')
        path = self.path()
        external = self.root / 'external'
        external.write_bytes(path.read_bytes())
        path.unlink()
        path.symlink_to(external)
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})
        before = external.read_bytes()
        with self.assertRaises(OSError):
            self.fire('Stop')
        self.assertEqual(before, external.read_bytes())
        path.unlink()
        path.write_bytes(before)
        path.chmod(0o644)
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})
        path.chmod(0o600)
        Path(self.store).chmod(0o755)
        with self.assertRaises(ValueError):
            obs.read(self.tmux, self.store, ['%0'], now=self.now)

    def test_reject_directory_symlink_hardlink_fifo_and_oversize(self):
        linked = self.root / 'link'
        linked.symlink_to(self.store)
        with self.assertRaises(OSError):
            obs.safe_dir(str(linked))
        self.fire('UserPromptSubmit')
        path = self.path()
        os.link(path, self.root / 'hardlink')
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})
        path.unlink()
        os.mkfifo(path, 0o600)
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})
        path.unlink()
        path.write_bytes(b'x' * (obs.MAX_BYTES + 1))
        path.chmod(0o600)
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})

    def test_malformed_duplicate_and_extra_metadata_not_adopted(self):
        self.fire('UserPromptSubmit')
        path = self.path()
        data = json.loads(path.read_text())
        self.assertTrue(obs.valid(data))
        data['prompt'] = 'never export this'
        path.write_text(json.dumps(data))
        self.assertEqual(self.read()['state'], 'unknown')
        self.fire('Stop')
        self.assertEqual(json.loads(path.read_text()), data)
        path.write_text('{"version":1,"version":1}')
        self.assertEqual(obs.read(self.tmux, self.store, ['%0'], now=self.now), {})

    def test_safe_directory_descriptor_survives_path_replacement(self):
        directory = obs.safe_dir(self.store)
        try:
            moved = self.root / 'moved'
            Path(self.store).rename(moved)
            Path(self.store).symlink_to(self.root)
            obs.save(directory, 'test', {'safe': True})
            self.assertTrue((moved / 'test.json').is_file())
            self.assertFalse((self.root / 'test.json').exists())
        finally:
            os.close(directory)

    @contextlib.contextmanager
    def held_lock(self):
        directory = obs.safe_dir(self.store)
        lock = obs.safe_open(directory, 'store.lock', os.O_RDWR)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            yield directory
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)  # forked hooks inherit this descriptor
            os.close(lock)
            os.close(directory)

    def fork_waiting_hook(self, pane, event, at):
        """Run one hook in a child; return once it has found the lock held."""
        reached, signal = os.pipe()
        pid = os.fork()
        if pid:
            os.close(signal)
            with os.fdopen(reached, 'rb') as stream:
                self.assertEqual(stream.read(1), b'x', 'hook never tried the lock')
            return pid
        status = 1
        try:
            flock = fcntl.flock

            def signalling(*args):
                try:
                    flock(*args)
                finally:
                    os.write(signal, b'x')
            obs.fcntl = types.SimpleNamespace(flock=signalling, LOCK_EX=fcntl.LOCK_EX, LOCK_NB=fcntl.LOCK_NB)
            obs.LOCK_WAIT = 60  # the parent releases the lock; a slow machine must not decide the result
            os.environ['TMUX_PANE'] = pane
            obs.observe(Tmux({**self.identity, 'id': pane}), self.store, event, 'session', now=at)
            status = 0
        except BlockingIOError:
            status = 2
        finally:
            os._exit(status)

    def test_sessions_that_start_together_all_get_a_record(self):
        panes = [f'%{index}' for index in range(1, 9)]
        with self.held_lock():
            hooks = [self.fork_waiting_hook(pane, 'SessionStart', self.now + 1) for pane in panes]
        self.assertEqual([os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) for pid in hooks], [0] * 8)
        for pane in panes:
            record = Path(self.store) / (obs.record_key({**self.identity, 'id': pane}) + '.json')
            self.assertTrue(record.exists(), pane)

    def test_a_writer_that_waited_cannot_overwrite_a_newer_record(self):
        self.fire('UserPromptSubmit')
        with self.held_lock() as directory:
            hook = self.fork_waiting_hook('%0', 'Stop', self.now + 1)
            key = obs.record_key(self.identity)
            newer = obs.reduce_event(obs.load(directory, key), 'UserPromptSubmit', '', '', self.now + 2)
            obs.save(directory, key, newer)
        self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(hook, 0)[1]), 0)
        self.assertEqual(json.loads(self.path().read_text()), newer)

    def test_a_hook_that_reaches_the_wait_limit_is_silent_and_writes_nothing(self):
        before = self.path().read_bytes()
        arguments = ['observe', '--socket', '/synthetic', '--store', self.store,
                     '--event', 'UserPromptSubmit', '--session', 'session']
        output = io.StringIO()
        with self.held_lock(), patch.object(obs, 'LOCK_WAIT', .05):
            with self.assertRaises(BlockingIOError):
                self.fire('UserPromptSubmit')
            with patch.object(sys, 'argv', ['helper', *arguments]), patch.object(obs, 'Tmux', lambda _: self.tmux), \
                    contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                self.assertIsNone(obs.main())
        self.assertEqual(output.getvalue(), '')
        self.assertEqual(self.path().read_bytes(), before)

    def test_a_store_that_another_hook_creates_first_is_used(self):
        self.store = str(self.root / 'new' / 'store')
        mkdir, safe_open, missing = os.mkdir, obs.safe_open, [True]

        def lost_race(*args, **kwargs):
            mkdir(*args, **kwargs)
            mkdir(*args, **kwargs)

        def missing_once(directory, name, flags):
            # macOS can answer ENOENT when several processes create one file at once.
            if name == 'store.lock' and missing:
                missing.clear()
                raise FileNotFoundError(name)
            return safe_open(directory, name, flags)
        with patch.object(os, 'mkdir', lost_race), patch.object(obs, 'safe_open', missing_once):
            self.fire('SessionStart')
        self.assertFalse(missing)
        self.assertTrue(self.path().exists())

    def test_total_store_capacity_reclaims_only_old_records_of_dead_processes(self):
        with patch.object(obs, 'MAX_RECORDS', 2):
            self.identity['id'] = '%1'
            with patch.dict(os.environ, TMUX_PANE='%1'):
                self.fire('SessionStart')
            self.identity['id'] = '%2'
            with patch.dict(os.environ, TMUX_PANE='%2'):
                with self.assertRaisesRegex(ValueError, 'store capacity'):
                    self.fire('SessionStart')
            self.assertEqual(len(list(Path(self.store).glob('*.json'))), 2)
            self.assertEqual(len(list(Path(self.store).glob('*.lock'))), 1)
            with patch.dict(os.environ, TMUX_PANE='%2'):
                with patch.object(obs, 'alive', return_value=False):
                    with self.assertRaisesRegex(ValueError, 'store capacity'):
                        self.fire('SessionStart')
                self.now += obs.TTL_NS
                with self.assertRaisesRegex(ValueError, 'store capacity'):
                    self.fire('SessionStart')
                with patch.object(obs, 'alive', return_value=False):
                    self.fire('SessionStart')
            self.assertEqual(len(list(Path(self.store).glob('*.json'))), 1)
            self.assertTrue(self.path().exists())

    def test_store_rejects_unsafe_retained_entries_and_recovers_temporary(self):
        temporary = Path(self.store) / ('.' + 'f' * 32)
        temporary.write_bytes(b'incomplete')
        temporary.chmod(0o600)
        self.fire('UserPromptSubmit')
        self.assertFalse(temporary.exists())
        unexpected = Path(self.store) / 'unrelated'
        unexpected.write_bytes(b'do not touch')
        with self.assertRaisesRegex(ValueError, 'unknown store entry'):
            self.fire('Stop')
        self.assertEqual(unexpected.read_bytes(), b'do not touch')
        unexpected.unlink()
        unsafe = Path(self.store) / ('f' * 64 + '.json')
        unsafe.symlink_to(self.root / 'not-a-record')
        with self.assertRaises(OSError):
            self.fire('Stop')

    def test_process_generation_and_ancestry(self):
        self.assertTrue(obs.descendant(os.getpid(), self.gen))
        self.assertEqual(obs.generation(obs.process(os.getpid())), self.gen)
        self.assertFalse(obs.valid_generation({'pid': os.getpid(), 'start': 'garbage'}))


if __name__ == '__main__':
    unittest.main()
