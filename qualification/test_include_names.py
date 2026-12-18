"""CLI parsing, short-name inspection and agent project-selection round trip."""
import json
import subprocess
import unittest
import test_work_notes as fixture_api


class IncludeNameCLITests(unittest.TestCase):
    def setUp(self):
        self.fixture = fixture_api.WorkNoteCLITests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.child = self.fixture.repo / ('a' * 64)
        self.child.mkdir()
        subprocess.run(['git', 'init', '-q', str(self.child)], check=True)
        self.member = self.fixture.run_project('register', '--path', str(self.child))['id']
        self.fixture.run_project('enable', '--project', self.member)

    def test_named_member_inspect_and_agent_save_round_trip(self):
        f = self.fixture
        f.run_project('include', '--project', f.project, '--member', self.member, '--name', 'Engine-甲')
        inspected = f.run_project('inspect', '--project', f.project)['projects'][0]
        self.assertEqual(inspected['included'][0]['name'], 'Engine-甲')
        self.assertEqual(inspected['included'][0]['root'], str(self.child))
        client = fixture_api.MCP(fixture_api.CLI, f.project, f.repo, f.env)
        try:
            tools = client.call('tools/list')['tools']
            choices = next(t for t in tools if t['name'] == 'remember')['inputSchema']['properties']['project']['enum']
            self.assertEqual(choices, ['repo', 'Engine-甲'])
            response = client.tool('remember', dict(summary='The synthetic exporter verifies checksums.', kind='procedure', evidence='Observed fixture output.', project='Engine-甲'))
            self.assertFalse(response['isError'])
            response = client.tool('recall', dict(query='exporter verifies checksums'))
            self.assertIn('Engine-甲', response['content'][0]['text'])
        finally:
            client.close()

    def test_invalid_names_and_remove_name_are_rejected_without_mutation(self):
        f = self.fixture
        f.run_project('include', '--project', f.project, '--member', self.member, '--name', '--')
        before = f.run_project('inspect', '--project', f.project)['projects'][0]['generation']
        for args in [
            ['--member', self.member, '--name', ''],
            ['--member', self.member, '--name', 'a' * 17],
            ['--member', self.member, '--name', 'repo'],
            ['--member', self.member, '--name', 'a\u200d'],
            ['--remove', self.member, '--name', 'Engine'],
        ]:
            result = subprocess.run([str(fixture_api.CLI), 'project', 'include', '--project', f.project, *args], env=f.env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(json.loads(result.stdout)['error']['code'], 'invalid_request')
        inspected = f.run_project('inspect', '--project', f.project)['projects'][0]
        self.assertEqual(inspected['generation'], before)
        self.assertEqual(inspected['included'][0]['name'], '--')


if __name__ == '__main__':
    unittest.main()
