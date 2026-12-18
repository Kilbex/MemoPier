"""Real-binary language guidance, count-only cache and usage regressions."""
import json
from pathlib import Path
import sqlite3
import unittest
import test_work_notes as work_fixture

CLI, MCP = work_fixture.CLI, work_fixture.MCP


class MemoryLanguageCLITests(unittest.TestCase):
    def setUp(self):
        self.fixture = work_fixture.WorkNoteCLITests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)

    def client(self):
        f = self.fixture
        return MCP(CLI, f.project, f.repo, f.env)

    def seed(self, english=0, chinese=0):
        client = self.client()
        try:
            for i in range(english):
                result = client.tool('remember', dict(summary=f'The release cache rebuild uses atomic replacement and verified fixture checks, number {i}.', kind='procedure', evidence=f'Observed in English fixture {i}.'))
                self.assertFalse(result['isError'])
            for i in range(chinese):
                result = client.tool('remember', dict(summary=f'项目的发布缓存必须先验证完整性，然后通过原子替换写入，编号{i}。', kind='procedure', evidence=f'在中文测试样例中验证了这个步骤，编号{i}。'))
                self.assertFalse(result['isError'])
        finally:
            client.close()

    def description(self, client):
        return next(t for t in client.call('tools/list')['tools'] if t['name'] == 'recall')['inputSchema']['properties']['query']['description']

    def test_english_hint_reply_scripts_and_usage_arithmetic(self):
        self.seed(english=5)
        client = self.client()
        try:
            self.assertEqual(self.description(client), 'Keywords. Memories here are mostly in English: write the query in English and keep identifiers as written.')
            for query, hint in [('缓存重建', True), ('release cache rebuild', False), ('修复 cache_v2', True), ('12345 🛠️', False)]:
                response = client.tool('recall', dict(query=query))
                self.assertFalse(response['isError'])
                text = response['content'][0]['text']
                self.assertEqual('Memories here are mostly in English; try the query in English.' in text, hint)
        finally:
            client.close()
        usage = self.fixture.run_project('usage', '--project', self.fixture.project)
        self.assertEqual(usage['recall']['total'], 4)
        groups = usage['recall']['by_script']
        self.assertEqual(sum(groups[k]['total'] for k in ['han', 'latin', 'mixed', 'other']), 4)
        for key in ['han', 'latin', 'mixed', 'other']:
            self.assertEqual(groups[key]['total'], 1)
            self.assertEqual(groups[key]['strong'] + groups[key]['weak_only'] + groups[key]['none'], 1)
        self.assertEqual(groups['latin']['strong'], 1)

    def test_chinese_mixed_unknown_and_cache_refresh(self):
        client = self.client()
        try:
            self.assertEqual(self.description(client), 'Keywords.')
        finally:
            client.close()
        self.seed(english=5, chinese=5)
        client = self.client()
        try:
            self.assertEqual(self.description(client), 'Keywords. Memories here are in English and Chinese: include the key terms in both.')
        finally:
            client.close()
        # Duplicate 0..4 are deliberately no-ops; 5..24 add twenty new Chinese
        # records. The newest recallable sample must invalidate the prior cache.
        self.seed(chinese=25)
        client = self.client()
        try:
            self.assertEqual(self.description(client), 'Keywords. Memories here are mostly in Chinese: write the query in Chinese and keep identifiers as written.')
            response = client.tool('recall', dict(query='unrelated astronomy nebula'))
            self.assertIn('Memories here are mostly in Chinese; try the query in Chinese.', response['content'][0]['text'])
        finally:
            client.close()
        inspected = self.fixture.run_project('inspect', '--project', self.fixture.project)['projects'][0]
        with sqlite3.connect(Path(inspected['store'], 'memopier.sqlite').as_uri() + '?mode=ro', uri=True) as db:
            rows = db.execute('SELECT sample_hash,json FROM memory_language_cache').fetchall()
        self.assertEqual(len(rows), 1)
        self.assertEqual(len(rows[0][0]), 64)
        self.assertEqual(json.loads(rows[0][1])['codes'], ['zh'])
        self.assertNotIn('release cache', rows[0][1])
        self.assertNotIn('发布缓存', rows[0][1])


if __name__ == '__main__':
    unittest.main()
