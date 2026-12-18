"""Real CLI/MCP work-note tests, exclusively in disposable homes/repositories."""
import concurrent.futures
import fcntl
import json
import os
from pathlib import Path
import re
import select
import sqlite3
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / '.build/release/memopier'
ROW_HEADING = ("Earlier sessions here, newest first: what the user asked in each and how its last reply began. "
               "Asked lines are the user's words to those sessions; reported lines are those agents' own words, "
               "not verified. A last-said line is what a session wrote before it stopped on a limit or an error; it is not a report. What the user asks you now comes first.")


class MCP:
    def __init__(self, binary, project, repo, env, actor='claude-code', client_name='worknote-fixture'):
        self.process = subprocess.Popen([str(binary), 'memory', 'mcp', '--project', project,
            '--workspace', str(repo), '--actor', actor, '--profile', 'agent'],
            env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.sequence = 0
        self.initialized = self.call('initialize', dict(protocolVersion='2025-11-25', capabilities={}, clientInfo=dict(name=client_name, version='1')))
        self.process.stdin.write(json.dumps(dict(jsonrpc='2.0', method='notifications/initialized')) + '\n')
        self.process.stdin.flush()

    def call(self, method, params=None):
        self.sequence += 1
        self.process.stdin.write(json.dumps(dict(jsonrpc='2.0', id=self.sequence, method=method, params=params or {})) + '\n')
        self.process.stdin.flush()
        if not select.select([self.process.stdout], [], [], 15)[0]:
            raise AssertionError('MCP fixture timed out')
        result = json.loads(self.process.stdout.readline())
        if 'error' in result:
            raise AssertionError(result['error'])
        return result['result']

    def tool(self, name, arguments=None):
        return self.call('tools/call', dict(name=name, arguments=arguments or {}))

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=15)
        self.process.stdout.close()


def _is_temporary_path(path: Path) -> bool:
    resolved = str(path.resolve())
    return any(
        resolved == prefix or resolved.startswith(prefix + '/')
        for prefix in ('/tmp', '/private/tmp', '/var', '/private/var')
    )


def _has_ancestor_codex_config(path: Path) -> bool:
    current = path.resolve()
    while True:
        if (current / '.codex' / 'config.toml').exists():
            return True
        if current.parent == current:
            return False
        current = current.parent


def _has_ancestor_git(path: Path) -> bool:
    current = path.resolve()
    while True:
        if (current / '.git').exists():
            return True
        if current.parent == current:
            return False
        current = current.parent


def _fixture_parent() -> Path:
    # WorkNoteRoot rejects /tmp and /var/folders, plain-folder tests must not
    # sit inside an ancestor Git repo, and Codex checks ancestor .codex/config.toml.
    candidates = []
    override = os.environ.get('MEMOPIER_TEST_DIR')
    if override:
        candidates.append(Path(override))
    caches = Path.home() / 'Library' / 'Caches'
    shared = Path.home().parent / 'Shared'
    candidates.extend([caches, shared, ROOT.parent, ROOT / '.build'])
    for candidate in candidates:
        try:
            candidate.mkdir(parents=True, exist_ok=True)
        except OSError:
            continue
        if (
            os.access(candidate, os.W_OK)
            and not _is_temporary_path(candidate)
            and not _has_ancestor_git(candidate)
            and not _has_ancestor_codex_config(candidate)
        ):
            return candidate
    caches.mkdir(parents=True, exist_ok=True)
    return caches


def isolated_env(home: Path) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in ('CODEX_HOME', 'CLAUDE_CONFIG_DIR', 'MEMOPIER_DATA')
    }
    env['HOME'] = str(home)
    env['MEMOPIER_HOME'] = str(home)
    return env


class WorkNoteCLITests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='work-note-fixture-', dir=_fixture_parent())
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.home = self.base / 'home'
        self.home.mkdir()
        self.repo = self.base / 'repo'
        self.repo.mkdir()
        self.env = isolated_env(self.home)
        subprocess.run(['git', 'init', '-q', str(self.repo)], env=self.env, check=True)
        registered = self.run_project('register', '--path', str(self.repo))
        self.project = registered['id']
        self.repo = Path(registered['root'])
        self.base = self.repo.parent
        self.run_project('enable', '--project', self.project)

    def run_project(self, *args):
        result = subprocess.run([str(CLI), 'project', *args], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)['result']

    def global_notes(self, *args):
        result = subprocess.run([str(CLI), 'worknotes', *args], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)['result']

    def note(self, session='fixture', agent='codex'):
        now = time.time()
        return dict(session=dict(agent=agent, id=session, surface='terminal'), started=now - 120,
            last_record=now - 40, observed=now, folder=str(self.repo), filed_as='started_here', state='ended',
            ending=dict(kind='finished'), first_prompt=dict(text='Repair the synthetic exporter.'),
            last_reply=dict(text='UNIQUE_WORKNOTE_QUOTE: all three fixture checks passed.'), writer='Fixture')

    def put(self, note, actor='user', check=True):
        result = subprocess.run([str(CLI), 'memory', '--project', self.project, '--actor', actor],
            input=json.dumps(dict(operation='worknote.put', parameters=note)), env=self.env,
            capture_output=True, text=True, timeout=15)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout)
        return json.loads(result.stdout)

    def test_executable_and_structural_hook_inspection_through_cli(self):
        plans = self.run_project('agents', '--project', self.project)['plans']
        plan = next(item for item in plans if item['agent'] == 'codex')
        folder = Path(self.env['MEMOPIER_HOME']) / '.codex'
        folder.mkdir(parents=True, exist_ok=True)
        config, hooks = folder / 'config.toml', folder / 'hooks.json'
        config.write_text(plan['config_toml'])
        hook = {'hooks': {'SessionStart': [plan['hooks_json_session_start']]}}
        hooks.write_text(json.dumps(hook))

        def status():
            return next(row for row in self.run_project('agents', '--project', self.project)['agents'] if row['agent'] == 'codex')

        self.assertEqual(status()['configuration'], 'configured')
        self.assertTrue(status()['digestHook'])
        hooks.write_text(json.dumps({'description': 'memopier memory brief codex-hook'}))
        self.assertFalse(status()['digestHook'])
        hooks.write_text(json.dumps(dict(hook, disableAllHooks=True)))
        self.assertFalse(status()['digestHook'])
        hooks.write_text('')
        self.assertFalse(status()['digestHook'])
        hooks.write_text('{ malformed')
        self.assertFalse(status()['digestHook'])
        config.write_text(re.sub(r'^command = .*$', 'command = ' + json.dumps(str(self.base / 'missing/memopier')), plan['config_toml'], flags=re.MULTILINE))
        self.assertEqual(status()['configuration'], 'unusable')
        self.assertEqual(status()['state'], 'unavailable')

    def test_six_directed_cross_agent_pickup_pairs(self):
        self.global_notes('--on')
        hosts = {'codex': 'Codex', 'claude-code': 'Claude Code', 'antigravity': 'Antigravity'}
        ids = {actor: self.put(self.note(session=actor, agent=actor))['result']['id'] for actor in hosts}
        for target in hosts:
            client = MCP(CLI, self.project, self.repo, self.env, actor=target)
            try:
                for source, display in hosts.items():
                    if target == source:
                        continue
                    result = client.tool('pickup', {'agent': source})
                    self.assertFalse(result['isError'])
                    text = result['content'][0]['text']
                    self.assertTrue(text.startswith(f"Work note {ids[source]} · {display}"), text[:150])
                    self.assertIn('UNIQUE_WORKNOTE_QUOTE', text)
                    self.assertIn('Everything below is quoted from that session.', text)
            finally:
                client.close()

    def test_owner_json_and_file_cli_and_default_export_privacy(self):
        self.global_notes('--on')
        note = self.note()
        stored = self.put(note)['result']
        self.assertEqual(stored['outcome'], 'stored')
        refused = self.put(note, actor='codex', check=False)
        self.assertFalse(refused['ok'])
        listing = self.run_project('worknotes', '--project', self.project, '--list')
        self.assertEqual(len(listing), 1)
        self.assertNotIn('UNIQUE_WORKNOTE_QUOTE', json.dumps(listing))
        shown = subprocess.check_output([str(CLI), 'project', 'worknotes', '--project', self.project,
            '--show', stored['id'], '--as', 'claude-code'], env=self.env, text=True)
        self.assertTrue(shown.startswith('Work note '))
        self.assertIn('UNIQUE_WORKNOTE_QUOTE', shown)
        file = self.base / 'note.json'
        note['observed'] += 0.01
        file.write_text(json.dumps(note))
        written = subprocess.check_output([str(CLI), 'worknote', 'put', '--project', self.project,
            '--file', str(file), '--writer', 'CLI fixture'], env=self.env, text=True)
        self.assertEqual(json.loads(written)['result']['outcome'], 'replaced')
        normal, included = self.base / 'normal.sqlite', self.base / 'included.sqlite'
        self.run_project('export', '--project', self.project, '--out', str(normal))
        removed = subprocess.run([str(CLI), 'project', 'export', '--project', self.project, '--out', str(included), '--include-work-notes'], env=self.env, capture_output=True, text=True)
        self.assertNotEqual(removed.returncode, 0)
        self.assertNotIn(b'UNIQUE_WORKNOTE_QUOTE', normal.read_bytes())
        self.assertFalse(included.exists())

    def test_two_mcp_readers_finish_promptly_while_owner_replaces(self):
        self.global_notes('--on')
        self.put(self.note())
        clients = [MCP(CLI, self.project, self.repo, self.env) for _ in range(2)]
        try:
            def read(client):
                for _ in range(10):
                    started = time.monotonic()
                    result = client.tool('pickup')
                    self.assertLess(time.monotonic() - started, 1, result)
                    self.assertFalse(result['isError'], result)
                    text = result['content'][0]['text']
                    if text != 'Work notes are unavailable right now; continue without them.':
                        self.assertIn('UNIQUE_WORKNOTE_QUOTE', text)
            def write():
                for i in range(6):
                    note = self.note(); note['observed'] += i / 100
                    self.put(note)
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
                futures = [pool.submit(read, c) for c in clients] + [pool.submit(write)]
                for future in futures:
                    future.result(timeout=30)
            # Contention may use the documented fallback, but no writes or
            # pickup outcomes may be lost, and an uncontended read must work.
            self.assertIn('UNIQUE_WORKNOTE_QUOTE', clients[0].tool('pickup')['content'][0]['text'])
            status = self.global_notes('--status')
            self.assertEqual(status['puts'], 7)
            self.assertEqual(status['pickups'], 21)
            self.assertEqual(sum(status['pickups_by_outcome'].values()), 21)
        finally:
            for client in clients:
                client.close()

    def test_antigravity_session_start_resolves_event_workspace(self):
        self.global_notes('--on')
        self.put(self.note(agent='antigravity'))
        command = [str(CLI), 'memory', 'brief', '--project', 'auto', '--actor', 'antigravity', '--format', 'antigravity-hook']
        for event in [{'cwd': str(self.repo)}, {'workspacePaths': [str(self.repo)]}]:
            result = subprocess.run(command, input=json.dumps(event), capture_output=True, text=True, env=self.env, cwd=self.base, check=True)
            message = json.loads(result.stdout)['injectSteps'][0]['systemMessage']['systemMessage']
            self.assertIn('pickup', message)
        result = subprocess.run(command, input='{}', capture_output=True, text=True, env=self.env, cwd=self.repo, check=True)
        self.assertEqual(json.loads(result.stdout), {})

    def test_codex_mcp_and_hook_deliver_one_fresh_line_with_fallback(self):
        self.global_notes('--on')
        self.put(self.note(agent='claude-code'))
        plan = next(item for item in self.run_project('agents', '--project', self.project)['plans']
                    if item['agent'] == 'codex')
        config = Path(self.env['MEMOPIER_HOME']) / '.codex/config.toml'
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text(plan['config_toml'])
        marker = 'pickup returns its final report, quoted.'
        command = [str(CLI), 'memory', 'brief', '--project', 'auto', '--actor', 'codex', '--format', 'codex-hook']

        def hook(source):
            output = subprocess.run(command, input=json.dumps(dict(cwd=str(self.repo), source=source)),
                                    capture_output=True, text=True, env=self.env, cwd=self.base, check=True)
            return json.loads(output.stdout)['hookSpecificOutput']['additionalContext']

        for managed in [True, False]:
            if not managed:
                self.run_project('disable', '--project', self.project)
            client = MCP(CLI, 'auto', self.repo, self.env, actor='codex', client_name='codex-mcp-client')
            try:
                fresh = hook('startup')
                self.assertEqual((client.initialized['instructions'] + fresh).count(marker), 1)
                self.assertNotIn('UNIQUE_WORKNOTE_QUOTE', fresh)
                self.assertEqual(hook('clear').count(marker), 1)
                self.assertNotIn(marker, hook('resume'))
                self.assertNotIn(marker, hook('compact'))
                self.assertIn('UNIQUE_WORKNOTE_QUOTE', client.tool('pickup')['content'][0]['text'])
            finally:
                client.close()
        # Registered repos widen the connection root, but a subdirectory still
        # receives exactly one fresh startup line from the MCP instructions.
        self.run_project('enable', '--project', self.project)
        nested = self.repo / 'Sources/Feature'
        nested.mkdir(parents=True)
        def nested_hook():
            output = subprocess.run(command, input=json.dumps(dict(cwd=str(nested), source='startup')),
                                    capture_output=True, text=True, env=self.env, cwd=self.base, check=True)
            return json.loads(output.stdout)['hookSpecificOutput']['additionalContext']
        self.assertNotIn(marker, nested_hook())
        for directory in [nested, nested.parent, self.repo]:
            override = directory / '.codex/config.toml'
            override.parent.mkdir(exist_ok=True)
            override.write_text('# project override\n')
            self.assertIn(marker, nested_hook())
            override.unlink()
        configured = config.read_text()
        config.write_text(configured.replace('tool_timeout_sec = 30', 'tool_timeout_sec = "invalid"'))
        self.assertIn(marker, nested_hook())
        config.unlink()
        self.assertEqual(hook('startup').count(marker), 1)
        config.write_text(re.sub(r'^command = .*$', 'command = ' + json.dumps(str(self.base / 'missing/memopier')),
                                 plan['config_toml'], flags=re.MULTILINE))
        self.assertEqual(hook('startup').count(marker), 1)

    def test_round19_funnel_named_fallback_selection_and_status_privacy(self):
        from cross_agent_costs import compact, tokens
        self.global_notes('--on')
        codex_id = self.put(self.note(session='codex-plan'))['result']['id']
        self.put(self.note(session='claude-review', agent='claude-code'))
        agy_id = self.put(self.note(session="agy-review", agent="antigravity"))["result"]["id"]
        clients = [MCP(CLI, self.project, self.repo, self.env, actor=actor)
                   for actor in ['codex', 'claude-code', 'antigravity']]
        try:
            for client in clients:
                self.assertLessEqual(tokens(compact([tool for tool in client.call('tools/list')['tools']
                                                     if tool['name'] == 'pickup'])), 150)
                client.tool('pickup')
                picked = client.tool('pickup', dict(agent='antigravity'))['content'][0]['text']
                self.assertTrue(picked.startswith('Work note ' + agy_id))
                exact = client.tool('pickup', dict(session=codex_id))['content'][0]['text']
                self.assertTrue(exact.startswith('Work note ' + codex_id))
                missing = client.tool('pickup', dict(session='work_0000000000000000'))['content'][0]['text']
                self.assertTrue(missing.startswith("That session's note is no longer kept; this is the newest one here.\n"))
                self.assertIn('UNIQUE_WORKNOTE_QUOTE', missing)
            status = self.global_notes('--status', '--json', '--roots')
            self.assertEqual(status['startup_lines_by_actor'], {'codex': 1, 'claude-code': 1, 'antigravity': 1})
            self.assertEqual(status['pickups_after_line_by_actor'], {'codex': 1, 'claude-code': 1, 'antigravity': 1})
            self.assertEqual(status['pickups_without_line_by_actor'], {'codex': 0, 'claude-code': 0, 'antigravity': 0})
            self.assertEqual(status['pickups_unjoined'], 0)
            self.assertEqual(status['pickups_by_selection'], {'default': 3, 'agent': 3, 'session': 6})
            self.assertEqual(status['put_lag_seconds']['over_600'], 0)
            for forbidden in ['UNIQUE_WORKNOTE_QUOTE', str(self.repo), str(self.base), 'root_key', 'workspace']:
                self.assertNotIn(forbidden, json.dumps(status))
            store = Path(self.env['MEMOPIER_HOME']) / 'Library/Application Support/MemoPierControl/worknotes.sqlite'
            with sqlite3.connect(store) as database:
                rows = [json.loads(row[0]) for row in database.execute("SELECT json FROM audit WHERE json_extract(json,'$.operation')='read.pickup'")]
            self.assertEqual({row['detail']['selection'] for row in rows}, {'default', 'agent', 'session'})
            self.assertEqual(len({row['session'] for row in rows}), 3)
        finally:
            for client in clients:
                client.close()

    def test_initialize_remembers_only_the_announced_note(self):
        self.global_notes('--on')
        old = self.note(session='old')
        old['last_record'] -= 10
        announced = self.put(old)['result']['id']
        client = MCP(CLI, self.project, self.repo, self.env)
        try:
            before = client.tool('pickup')['content'][0]['text']
            self.assertTrue(before.startswith('Work note ' + announced))
            self.put(self.note(session='next'))
            after = client.tool('pickup')['content'][0]['text']
            self.assertTrue(after.startswith('A newer session has ended here since this one started;'))
            self.assertIn('The one announced at the start was ' + announced + '.', after)
            self.assertTrue(client.tool('pickup', dict(agent='codex'))['content'][0]['text'].startswith('Work note '))
        finally:
            client.close()

    def test_hook_and_initialize_share_a_bounded_startup_wait(self):
        import threading
        self.global_notes('--on')
        self.put(self.note())
        lock = Path(self.env['MEMOPIER_HOME']) / 'Library/Application Support/MemoPierControl/policy.lock'
        # The line waits at most 1.5 s. MCP initialize then keeps its 5 s frame budget for the
        # guidance and digest without the line; the hook has 2 s in all.
        for mode, holds in [('hook', [1, 5]), ('mcp', [1, 3, 7])]:
            for hold in holds:
                acquired = threading.Event()
                stop = threading.Event()
                def writer():
                    with lock.open('r+') as f:
                        fcntl.flock(f, fcntl.LOCK_EX)
                        acquired.set()
                        stop.wait(hold)
                thread = threading.Thread(target=writer)
                thread.start()
                acquired.wait()
                try:
                    start = time.monotonic()
                    if mode == 'hook':
                        result = subprocess.run([str(CLI), 'memory', 'brief', '--actor', 'codex', '--format', 'codex-hook'],
                            input=json.dumps(dict(cwd=str(self.repo))), capture_output=True, env=self.env, text=True, check=True)
                        line = json.loads(result.stdout)['hookSpecificOutput']['additionalContext']
                    else:
                        client = MCP(CLI, 'auto', self.repo, self.env)
                        line = client.initialized.get('instructions', '')
                        client.close()
                    self.assertEqual('pickup returns its final report' in line, hold == 1)
                    if mode == 'hook':
                        self.assertLess(time.monotonic() - start, 2)
                    else:
                        self.assertEqual('Project Memory is shared' in line, hold < 5)
                        self.assertLess(time.monotonic() - start, 6)
                finally:
                    stop.set()
                    thread.join()
        self.assertEqual(self.global_notes('--status')['startup_by_outcome'], dict(line=2, busy=3))

    def test_old_helper_still_recalls_and_saves_migrated_store(self):
        old = os.environ.get('MEMOPIER_OLD_HELPER')
        if not old:
            self.skipTest('qualification receipt runs this with the helper built from 17f2674')
        self.global_notes('--on')
        self.put(self.note())
        client = MCP(old, self.project, self.repo, self.env, actor='codex')
        try:
            saved = client.tool('remember', dict(summary='Synthetic exporter uses atomic replacement.', kind='procedure', evidence='Verified fixture output.'))
            self.assertFalse(saved['isError'], saved)
            recalled = client.tool('recall', dict(query='exporter atomic replacement'))
            self.assertFalse(recalled['isError'], recalled)
            self.assertIn('Synthetic exporter', recalled['content'][0]['text'])
        finally:
            client.close()

    def test_busy_policy_pickup_falls_back_through_real_transports(self):
        self.global_notes('--on')
        self.put(self.note())
        ordinary = self.base / 'ordinary'
        ordinary.mkdir()
        policy_lock = Path(self.env['MEMOPIER_HOME']) / 'Library/Application Support/MemoPierControl/policy.lock'
        fallback = 'Work notes are busy right now. Call pickup once more before you continue.'
        for project, folder in [(self.project, self.repo), ('auto', ordinary)]:
            client = MCP(CLI, project, folder, self.env)
            try:
                for transport in ['mcp', 'json']:
                    with self.subTest(project=project, transport=transport):
                        with policy_lock.open('r+') as locked:
                            fcntl.flock(locked, fcntl.LOCK_EX)
                            started = time.monotonic()
                            if transport == 'mcp':
                                response = client.tool('pickup')
                                text = response.get('content', [{}])[0].get('text')
                                ok = not response.get('isError', True)
                            else:
                                args = [str(CLI), 'memory', '--project', project, '--actor', 'claude-code', '--profile', 'agent']
                                if project == 'auto':
                                    args += ['--workspace', str(folder)]
                                result = subprocess.run(args, input=json.dumps(dict(operation='pickup')), env=self.env,
                                    capture_output=True, text=True, timeout=10)
                                response = json.loads(result.stdout)
                                text = response.get('result', {}).get('text')
                                ok = response.get('ok') and result.returncode == 0
                            elapsed = time.monotonic() - started
                        self.assertGreater(elapsed, 1.9)
                        self.assertLess(elapsed, 2.2, response)
                        self.assertTrue(ok, response)
                        self.assertEqual(text, fallback)
            finally:
                client.close()
        status = self.global_notes('--status')
        self.assertEqual(status['pickups_by_outcome']['busy'], 4)
        self.assertEqual(status['pickups_by_outcome'].get('none', 0), 0)
        self.assertEqual(len(self.run_project('worknotes', '--project', self.project, '--list')), 1)


    def test_round21_rows_run_sentence_claude_pointer_and_status(self):
        self.global_notes('--on')
        now, ids = time.time(), []
        for index, (agent, request) in enumerate([('codex', 'Write the release notes for the exporter.'),
                ('claude-code', 'Review the parser module and list its failing cases.'),
                ('codex', 'REVIEW the parser module and list its failing cases'),
                ('claude-code', 'Measure how long the importer takes on the large fixture.')]):
            note = self.note(session=f'run-{index}', agent=agent)
            note['last_record'] = now - 60 - index * 60
            note['started'] = note['last_record'] - 30
            note['first_prompt'] = dict(text=request + ' UNIQUE_ROW_REQUEST', at=note['started'] + 1)
            ids.append(self.put(note)['result']['id'])
        memory = Path(self.env['MEMOPIER_HOME']) / '.claude/projects' / re.sub(r'[^a-zA-Z0-9]', '-', str(self.repo)) / 'memory'
        memory.mkdir(parents=True)
        (memory / 'MEMORY.md').write_text('- index\n')
        for index in range(2):
            (memory / f'note-{index}.md').write_text('UNOPENED_CLAUDE_NOTE\n')
        clients = {actor: MCP(CLI, self.project, self.repo, self.env, actor=actor) for actor in ['codex', 'claude-code']}
        try:
            for actor, client in clients.items():
                line = client.initialized['instructions'].split('\n\n')[0]
                self.assertTrue(line.endswith('pickup returns its final report, quoted. It also lists 3 earlier requests here.'), line)
                text = client.tool('pickup')['content'][0]['text']
                self.assertTrue(text.startswith('Work note ' + ids[0]), text[:80])
                rows = text.split(ROW_HEADING + '\n', 1)[1].splitlines()
                self.assertEqual([row[:21] for row in rows if row.startswith('work_')], ids[1:])
                self.assertIn('    asked: same request as ' + ids[1], rows)
                pointer = 'Claude Code keeps 2 notes of its own for this folder, newest 0 min ago: ~/.claude/projects/'
                self.assertEqual(pointer in text, actor == 'codex', text[:600])
                self.assertNotIn('UNOPENED_CLAUDE_NOTE', text)
            status = self.global_notes('--status', '--json', '--roots')
            self.assertEqual(status['startup_lines_with_run_sentence'], 2)
            self.assertEqual((status['pickups_with_rows'], status['rows_listed'], status['rows_same_request']), (2, 6, 2))
            self.assertEqual(status['pickups_naming_claude_notes'], 1)
            self.assertEqual(status['session_pickups_after_rows'], 0)
            for forbidden in ['UNIQUE_ROW_REQUEST', 'UNOPENED_CLAUDE_NOTE', str(self.repo), '.claude']:
                self.assertNotIn(forbidden, json.dumps(status))
            clients['codex'].tool('pickup', dict(session=ids[3]))
            self.assertEqual(self.global_notes('--status', '--json')['session_pickups_after_rows'], 1)
        finally:
            for client in clients.values():
                client.close()

    def test_round21_plain_folder_keeps_its_notes_after_git_init(self):
        self.global_notes('--on')
        folder = self.base / 'plain'
        folder.mkdir()

        def put(session):
            note = self.note(session=session)
            note['folder'] = str(folder)
            file = self.base / f'{session}.json'
            file.write_text(json.dumps(note))
            return json.loads(subprocess.check_output([str(CLI), 'worknote', 'put', '--root', str(folder), '--file', str(file)],
                env=self.env, text=True))['result']['id']
        before = put('before-init')
        subprocess.run(['git', 'init', '-q', str(folder)], check=True)
        client = MCP(CLI, 'auto', folder, self.env)
        try:
            self.assertIn('pickup returns its final report, quoted.', client.initialized['instructions'].split('\n\n')[0])
            self.assertTrue(client.tool('pickup')['content'][0]['text'].startswith('Work note ' + before))
        finally:
            client.close()
        put('after-init')
        self.assertEqual(self.global_notes('--status', '--json')['roots'], 1)

    def test_round22_reported_rows_abandoned_start_and_status(self):
        self.global_notes('--on')
        now, ids = time.time(), []
        # A finished session, two earlier finished ones with long reports, one stopped, then an
        # abandoned start: stopped by the user after 40 seconds with no file changed.
        for index, (agent, kind, files) in enumerate([('codex', 'finished', 2), ('claude-code', 'finished', 1),
                ('codex', 'finished', 1), ('claude-code', 'stoppedByYou', 1)]):
            note = self.note(session=f'run-{index}', agent=agent)
            note['last_record'] = now - 120 - index * 60
            note['started'] = note['last_record'] - 600
            note['ending'] = dict(kind=kind)
            note['files'] = [dict(path=f'Sources/file-{index}-{n}.swift') for n in range(files)]
            note['files_total'] = files
            note['first_prompt'] = dict(text=f'Review module {index} for bugs and fix them.', at=note['started'] + 1)
            note['last_reply'] = dict(text=f'UNIQUE_REPORTED_TEXT {index}: ' + 'fixed ' * 100, at=note['last_record'])
            ids.append(self.put(note)['result']['id'])
        abandoned = self.note(session='abandoned', agent='codex')
        abandoned.update(started=now - 70, last_record=now - 30, ending=dict(kind='stoppedByYou'), files=[], files_total=0)
        abandoned_id = self.put(abandoned)['result']['id']
        clients = {actor: MCP(CLI, self.project, self.repo, self.env, actor=actor) for actor in ['codex', 'claude-code']}
        try:
            for actor, client in clients.items():
                line = client.initialized['instructions'].split('\n\n')[0]
                self.assertIn('2 files changed, last turn finished). pickup returns its final report, quoted. It also lists 3 earlier requests here.', line)
                text = client.tool('pickup')['content'][0]['text']
                self.assertTrue(text.startswith('Work note ' + ids[0]), text[:80])
                self.assertNotIn(abandoned_id, text)
                rows = text.split(ROW_HEADING + '\n', 1)[1].splitlines()
                self.assertEqual([row[:21] for row in rows if row.startswith('work_')], ids[1:])
                reported = [row for row in rows if row.startswith('    reported (')]
                self.assertEqual(len(reported), 2, rows)
                for index, row in zip([1, 2], reported):
                    self.assertTrue(row.endswith(' characters left out)'), row)
                    self.assertIn(f'UNIQUE_REPORTED_TEXT {index}: fixed', row)
                    # The stored reply on one line, its outer blank space not quoted: 300 shown, the rest counted.
                    reply = (f'UNIQUE_REPORTED_TEXT {index}: ' + 'fixed ' * 100).strip()
                    self.assertEqual(row.split('): ', 1)[1], reply[:300] + f'… ({len(reply) - 300} characters left out)')
            # Its id still serves the abandoned start.
            self.assertTrue(clients['codex'].tool('pickup', dict(session=abandoned_id))['content'][0]['text'].startswith('Work note ' + abandoned_id))
            status = self.global_notes('--status', '--json')
            self.assertEqual((status['rows_reported'], status['pickups_with_reported_rows']), (2 + 2 + 3, 3))
            self.assertEqual(status['pickups_skipping_abandoned_starts'], 2)
            self.assertEqual(status['startup_lines_skipping_abandoned_starts'], 2)
            for forbidden in ['UNIQUE_REPORTED_TEXT', str(self.repo)]:
                self.assertNotIn(forbidden, json.dumps(status))
        finally:
            for client in clients.values():
                client.close()


if __name__ == '__main__':
    unittest.main()
