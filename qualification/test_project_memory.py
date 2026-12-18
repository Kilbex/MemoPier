"""Host configuration examples are isolated, project-bound, optional, and parseable."""
import json
from pathlib import Path
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]


class HostExamples(unittest.TestCase):
    def test_claude_and_codex_examples_resolve_enabled_projects_automatically(self):
        claude = json.loads((ROOT/'examples/claude-code.mcp.json').read_text())['mcpServers']['memopier']
        codex = tomllib.loads((ROOT/'examples/codex.config.toml').read_text())['mcp_servers']['memopier']
        for host, server in [('claude-code', claude), ('codex', codex)]:
            args = server['args']
            self.assertEqual(args[:2], ['memory', 'mcp'])
            self.assertEqual(args[args.index('--profile')+1], 'agent')
            self.assertEqual(args[args.index('--project')+1], 'auto')
            self.assertEqual(args[args.index('--actor')+1], host)
            self.assertNotIn('--workspace', args)
            self.assertEqual(server['env']['MEMOPIER_HOME'], '/ISOLATED/CONTROL/HOME')
        self.assertFalse(codex['required'])
        self.assertEqual(claude['command'], codex['command'])

    def test_codex_digest_hook_uses_the_fail_open_brief_command(self):
        group = json.loads((ROOT/'examples/codex.hooks.json').read_text())['hooks']['SessionStart'][0]
        self.assertNotIn('resume', group['matcher'].split('|'))
        hook = group['hooks'][0]
        self.assertIn('memory brief --project auto --actor codex --format codex-hook', hook['command'])
        self.assertLessEqual(hook['timeout'], 5)
