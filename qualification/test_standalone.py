"""Exercise the standalone release exactly as an owner would, with no installed hosts."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PRODUCTS = ROOT / '.build/release'


class Standalone(unittest.TestCase):
    def setUp(self):
        caches = Path.home() / 'Library/Caches'
        caches.mkdir(parents=True, exist_ok=True)
        directory = tempfile.TemporaryDirectory(prefix='memopier owner ', dir=caches)
        self.addCleanup(directory.cleanup)
        base = Path(directory.name).resolve()
        self.home, self.project = base / 'home', base / 'project'
        for folder in [self.home, self.project, base / 'bin', base / 'libexec']:
            folder.mkdir(mode=0o700)
        for name in ['memopier', 'memopier-writer']:
            shutil.copy2(PRODUCTS / name, base / 'libexec' / name)
            (base / 'bin' / name).symlink_to('../libexec/' + name)
        bundle = 'MemoPier_MemoPierKit.bundle'
        shutil.copytree(PRODUCTS / bundle, base / 'libexec' / bundle)
        self.cli = base / 'bin/memopier'
        self.env = {'HOME': str(self.home), 'MEMOPIER_HOME': str(self.home),
                    'MEMOPIER_DATA': str(self.home / 'data'), 'PATH': '/usr/bin:/bin'}
        self.control = self.home / 'Library/Application Support/MemoPierControl'

    def call(self, *args, codes=(0,), text=False):
        result = subprocess.run([self.cli, *args], cwd=self.project, env=self.env, capture_output=True,
                                input='', text=True, timeout=20)
        self.assertIn(result.returncode, codes, (args, result.stdout, result.stderr))
        return result.stdout if text else json.loads(result.stdout)

    def test_owner_lifecycle(self):
        self.assertGreater(self.call('verify-resources')['secret_rules'], 0)
        self.assertEqual(self.call('doctor', '--json', codes=(2,))['exit_code'], 2)
        hosts = ('--agents', 'claude-code,codex,antigravity', '--writer', '--app-bridge')
        self.call('init', *hosts, '--dry-run', codes=(2,))
        self.assertFalse(self.control.exists())
        first = self.call('init', *hosts, '--yes')
        self.assertEqual(first['status'], 'initialized')
        self.assertEqual(len(first['agents']), 3)
        self.assertEqual(self.call('writer', 'status', '--json')['state'], 'hooks_active')
        self.assertEqual(self.call('writer', 'scan', '--since', '1h', '--dry-run', '--json')['result']['written'], 0)
        self.assertEqual(self.call('init', *hosts, '--yes')['status'], 'already_initialized')
        self.call('agent', 'remember', '--kind', 'procedure', '--summary', 'Run make db-check before release',
                  '--evidence', 'Fixture release policy', text=True)
        result = self.call('agent', 'recall', 'db-check', '--actor', 'codex', text=True)
        self.assertIn('Run make db-check', result)
        self.assertIn('antigravity', result)
        report = self.call('doctor', '--json', '--check-mcp', codes=(0, 2))
        self.assertNotIn('db-check', json.dumps(report))
        self.call('writer', 'undo', '--undo', first['writer_receipt'], text=True)
        for row in reversed(first['agents']):
            self.call('project', 'undo-connection', '--undo', row['receipt'])
        for path in ['.claude.json', '.claude/settings.json', '.codex/config.toml', '.codex/hooks.json',
                     '.gemini/config/hooks.json', '.gemini/config/mcp_config.json', '.gemini/config/skills/memopier/SKILL.md']:
            self.assertFalse((self.home / path).exists(), path)

    def test_corrupt_screening_rules_stop_setup_and_capture(self):
        bundle = self.cli.resolve().parent / 'MemoPier_MemoPierKit.bundle'
        rules, = bundle.rglob('RuleResources/secret-rules.json')
        # A syntactically valid subset still drops provider-specific checks.
        rules.write_text(json.dumps(json.loads(rules.read_text())[:1]))
        secret = 'npm_' + 'a' * 36
        self.assertIn('secret-rules.json', self.call('init', '--yes', codes=(1,))['summary'])
        for args in [('verify-resources',), ('writer', 'enable', '--agents', 'codex'),
                     ('agent', 'remember', '--kind', 'fact', '--summary', 'Fixture.', '--evidence', secret)]:
            result = subprocess.run([self.cli, *args], cwd=self.project, env=self.env,
                                    capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(secret, result.stdout + result.stderr)
            self.assertIn('secret-rules.json', result.stdout + result.stderr)
        self.assertEqual(self.call('memory', 'brief', '--project', 'auto', '--actor', 'antigravity',
                                   '--format', 'antigravity-hook'), {})
        self.assertFalse(self.control.exists())

    def test_antigravity_startup_handshake_does_not_prove_app_binding(self):
        self.call('init', '--agents', 'antigravity', '--app-bridge', '--yes')

        def handshake(folder, capabilities):
            messages = [
                dict(id=1, method='initialize', params=dict(protocolVersion='2025-11-25',
                     clientInfo=dict(name='antigravity-client', version='v1.0.0'), capabilities=capabilities)),
                dict(method='notifications/initialized'),
                dict(id=2, method='tools/list', params={}),
            ]
            wire = ''.join(json.dumps(dict(jsonrpc='2.0', **m)) + '\n' for m in messages)
            process = subprocess.run(
                [self.cli, 'memory', 'mcp', '--actor', 'antigravity', '--project', 'auto', '--profile', 'agent'],
                cwd=folder, env=self.env, input=wire, capture_output=True, text=True, timeout=10, check=True)
            responses = [json.loads(line) for line in process.stdout.splitlines()]
            self.assertEqual([r.get('id') for r in responses], [1, 2])
            tools = {tool['name'] for tool in responses[1]['result']['tools']}
            report = self.call('doctor', '--json', codes=(0, 2))
            status = next(row for row in report['agents'] if row['agent'] == 'antigravity')
            return tools, status['appStatus']

        # App 2.37.0 advertised only elicitation on a fresh profile. That
        # handshake cannot distinguish the App from the CLI, even with cwd.
        self.assertEqual(handshake('/', {'elicitation': {}}), (set(), None))
        tools, status = handshake(self.project, {'elicitation': {}})
        self.assertIn('recall', tools)
        self.assertIsNone(status)
        app = {'extensions': {'com.google.antigravity/ui': {}}}
        self.assertEqual(handshake('/', app), (set(), 'Bridge active (hook + CLI)'))
        self.assertEqual(handshake(self.project, app)[1], 'Connected (native MCP)')

    def test_stale_consent_and_legacy_isolation(self):
        self.call('install', '--apply', codes=(1,), text=True)
        self.assertFalse(any(self.home.iterdir()))
        args = ('writer', 'enable', '--agents', 'codex')
        token = self.call(*args)['review_token']
        self.assertFalse(self.control.exists())
        (self.home / '.codex').mkdir()
        hooks = self.home / '.codex/hooks.json'
        hooks.write_text('{"unrelated": 1}')
        self.call(*args, '--apply', '--review-token', token, codes=(3,), text=True)
        self.assertEqual(hooks.read_text(), '{"unrelated": 1}')
        self.assertFalse(self.control.exists())
